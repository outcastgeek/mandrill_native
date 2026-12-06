//! RPC query and mutation atoms with typed failures.

use super::{InvalidationError, InvalidationKey, InvalidationRegistry, ReactiveQuery};
use crate::reactive_query;
use crate::rpc::{
    HasRpcChannel, RpcCallId, RpcChannel, RpcClient, RpcClientError, RpcClientMiddleware,
    RpcClientMiddlewareError,
};
use crate::{Effect, Stream};
use std::collections::BTreeMap;
use std::sync::Arc;

// Own the immutable affected-key snapshot while the funded registry consumes
// its iterator. No temporary Vec is needed between acknowledgement and commit.
fn mutation_keys(
    keys: impl AsRef<[InvalidationKey]> + Send + 'static,
) -> impl Iterator<Item = InvalidationKey> + Send + 'static {
    let mut next = 0;
    std::iter::from_fn(move || {
        let key = keys.as_ref().get(next).cloned();
        if key.is_some() {
            next += 1;
        }
        key
    })
}

/// Caller-selected query cursors and RPC permit-cleanup storage. Retaining
/// this descriptor never prepares another region or selects system storage.
pub struct RpcQueryMemory<A, E, Backend, R>
where
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
    R: Send + Sync + 'static,
{
    query: super::ReactiveQueryMemory<A, RpcClientError<E, Backend>>,
    construction: crate::EffectConstruction<R, RpcClientError<E, Backend>>,
    execution: crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
    channel_environment: Arc<()>,
}
impl<A, E, Backend, R> RpcQueryMemory<A, E, Backend, R>
where
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Errors
    ///
    /// Returns checked ownership refusal while retaining the supplied memory
    /// authorities. No query or RPC is executed.
    pub fn try_new(
        query: &super::ReactiveQueryMemory<A, RpcClientError<E, Backend>>,
        construction: &crate::EffectConstruction<R, RpcClientError<E, Backend>>,
        execution: &crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
        channel_environment: Arc<()>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            query: query.try_clone()?,
            construction: construction.try_clone()?,
            execution: execution.try_clone()?,
            channel_environment,
        })
    }
}

/// The observable error is the complete typed RPC client error. Domain,
/// request/response schema, protocol, admission and transport failures do not
/// collapse into a single missing-value state.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `R`: Environment type.
pub struct RpcQueryAtom<Q, A, E, Backend, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    query: ReactiveQuery<A, RpcClientError<E, Backend>, R>,
    _request: std::marker::PhantomData<fn() -> Q>,
}

impl<Q, A, E, Backend, R> RpcQueryAtom<Q, A, E, Backend, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    /// Construct a `RpcQueryAtom` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `Backend`: Backend-specific error or provider type.
    /// - `R`: Environment type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    ///
    /// # Parameters
    /// - `registry` (`InvalidationRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `dependencies` (`impl IntoIterator<Item = InvalidationKey>`): The dependencies supplied to this operation.
    /// - `client` (`RpcClient<Q, A, E, Backend>`): Client capability used to submit or observe the remote call.
    /// - `request` (`impl Fn() -> Q + Send + Sync + 'static`): The typed request to process.
    /// - `call` (`impl Fn() -> RpcCallId + Send + Sync + 'static`): Identity and contents of the selected RPC call.
    /// - `metadata` (`impl Fn() -> BTreeMap<Arc<str>, Arc<str>> + Send + Sync + 'static`): Version, identity, or protection data associated with the payload.
    ///
    /// # Returns
    /// Type: `Result<Self, ReactiveQueryError>`; caller memory funds the lazy evaluator.
    ///
    /// # Errors
    ///
    /// Returns checked query/evaluator/dependency admission failure, including
    /// missing stored invalidation or insufficient selected key storage. Request,
    /// call-ID and metadata factories remain deferred until evaluation.
    pub fn new(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        client: RpcClient<Q, A, E, Backend>,
        request: impl Fn() -> Q + Send + Sync + 'static,
        call: impl Fn() -> RpcCallId + Send + Sync + 'static,
        metadata: impl Fn() -> BTreeMap<Arc<str>, Arc<str>> + Send + Sync + 'static,
        memory: RpcQueryMemory<A, E, Backend, R>,
    ) -> Result<Self, super::ReactiveQueryError> {
        Self::new_with_memory(
            registry,
            dependencies,
            client,
            request,
            call,
            metadata,
            memory,
        )
    }

    /// Construct the normal RPC query with a regional evaluator and the
    /// client's preadmitted typed permit cleanup. Request, call-ID and metadata
    /// factories remain lazy and run in their original order on evaluation.
    ///
    /// # Errors
    ///
    /// Returns checked query/evaluator/dependency admission failure, including
    /// missing stored invalidation or insufficient selected key storage. Request,
    /// call-ID and metadata factories remain deferred until evaluation.
    pub fn new_with_memory(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        client: RpcClient<Q, A, E, Backend>,
        request: impl Fn() -> Q + Send + Sync + 'static,
        call: impl Fn() -> RpcCallId + Send + Sync + 'static,
        metadata: impl Fn() -> BTreeMap<Arc<str>, Arc<str>> + Send + Sync + 'static,
        memory: RpcQueryMemory<A, E, Backend, R>,
    ) -> Result<Self, super::ReactiveQueryError> {
        let RpcQueryMemory {
            query,
            construction,
            execution,
            channel_environment,
        } = memory;
        let evaluate = move || {
            client.call(
                &construction,
                &execution,
                Arc::clone(&channel_environment),
                request(),
                call(),
                metadata(),
            )
        };
        let query = crate::reactive_query! {
            registry: registry,
            dependencies: dependencies,
            evaluate: evaluate,
            memory: &query,
        }?;
        Ok(Self {
            query,
            _request: std::marker::PhantomData,
        })
    }

    #[must_use]
    /// Return the stream associated with this value.
    ///
    /// # Type parameters
    /// - `Q`: Request type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Stream<super::AsyncResult<A, RpcClientError<E, Backend>>, super::ReactiveQueryError, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn stream(
        &self,
    ) -> Stream<super::AsyncResult<A, RpcClientError<E, Backend>>, super::ReactiveQueryError, R>
    {
        self.query.stream()
    }

    #[must_use]
    /// Evaluate the selected query through its declared dependencies.
    ///
    /// # Type parameters
    /// - `Q`: Request type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `&ReactiveQuery<A, RpcClientError<E, Backend>, R>`.
    pub const fn query(&self) -> &ReactiveQuery<A, RpcClientError<E, Backend>, R> {
        &self.query
    }
}

/// Middleware contributes its own typed failure channel to the observable
/// query. The reactive layer never converts that failure to a missing value.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `DomainError`: Expected domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `MiddlewareError`: Error produced by the middleware layer.
/// - `R`: Environment type.
pub struct RpcMiddlewareQueryAtom<A, DomainError, Backend, MiddlewareError, R>
where
    A: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    query: ReactiveQuery<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R>,
}

/// Deferred request factories evaluated when a middleware query executes.
pub struct RpcMiddlewareQueryRequest<Request, Call, Metadata> {
    /// Build the typed request.
    pub request: Request,
    /// Select the RPC call identity.
    pub call: Call,
    /// Build the call metadata.
    pub metadata: Metadata,
}

impl<A, DomainError, Backend, MiddlewareError, R>
    RpcMiddlewareQueryAtom<A, DomainError, Backend, MiddlewareError, R>
where
    A: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Build a mutation atom from a typed RPC call and invalidation policy.
    ///
    /// # Type parameters
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `registry` (`InvalidationRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `dependencies` (`impl IntoIterator<Item = InvalidationKey>`): The dependencies supplied to this operation.
    /// - `call` (`impl Fn() -> Effect<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R> + Send + Sync + 'static`): Identity and contents of the selected RPC call.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns checked reactive-query or dependency admission failure before
    /// invoking the supplied middleware call factory.
    pub fn from_call(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        call: impl Fn() -> Effect<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R>
        + Send
        + Sync
        + 'static,
        memory: &super::ReactiveQueryMemory<
            A,
            RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
        >,
    ) -> Result<Self, super::ReactiveQueryError> {
        Ok(Self {
            query: reactive_query! {
            registry: registry, dependencies: dependencies, evaluate: call, memory: memory,
            }?,
        })
    }

    #[must_use]
    /// Return the stream associated with this value.
    ///
    /// # Type parameters
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Stream<super::AsyncResult<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>>, super::ReactiveQueryError, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn stream(
        &self,
    ) -> Stream<
        super::AsyncResult<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>>,
        super::ReactiveQueryError,
        R,
    > {
        self.query.stream()
    }

    #[must_use]
    /// Evaluate the selected query through its declared dependencies.
    ///
    /// # Type parameters
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `&ReactiveQuery<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R>`.
    pub const fn query(
        &self,
    ) -> &ReactiveQuery<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R> {
        &self.query
    }
}

impl<A, DomainError, Backend, MiddlewareError, R>
    RpcMiddlewareQueryAtom<A, DomainError, Backend, MiddlewareError, R>
where
    A: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    /// Construct a `RpcMiddlewareQueryAtom` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `Q`: Request type. Bounds: `Send + 'static`.
    /// - `Raw`: Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `registry` (`InvalidationRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `dependencies` (`impl IntoIterator<Item = InvalidationKey>`): The dependencies supplied to this operation.
    /// - `client` (`RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>`): Client capability used to submit or observe the remote call.
    /// - `request`: Deferred factories for the typed request, call identity and metadata.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns checked reactive-query or dependency admission failure. Request,
    /// call-ID, metadata and middleware execution remain deferred.
    pub fn new<Q: Send + 'static, Raw: Send + 'static>(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        client: RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>,
        request: RpcMiddlewareQueryRequest<
            impl Fn() -> Q + Send + Sync + 'static,
            impl Fn() -> RpcCallId + Send + Sync + 'static,
            impl Fn() -> BTreeMap<Arc<str>, Arc<str>> + Send + Sync + 'static,
        >,
        query_memory: &super::ReactiveQueryMemory<
            A,
            RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
        >,
        memory: crate::rpc::RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>,
    ) -> Result<Self, super::ReactiveQueryError> {
        let RpcMiddlewareQueryRequest {
            request,
            call,
            metadata,
        } = request;
        Self::from_call(
            registry,
            dependencies,
            move || client.call(&memory, request(), call(), metadata()),
            query_memory,
        )
    }
}

#[derive(Debug)]
/// A remote mutation failure that distinguishes uncommitted and committed outcomes.
///
/// # Type parameters
/// - `E`: Domain-error type.
/// - `Backend`: Backend-specific error or provider type.
pub enum RpcMutationError<E, Backend> {
    /// Retaining local bounded allocation authority was refused before the call.
    Memory(crate::memory::MemoryError),
    /// The client could not complete or decode the call. Retains the `RpcClientError<E, Backend>` detail.
    Client(RpcClientError<E, Backend>),
    /// The server replied successfully, but local invalidation failed. The
    /// authoritative remote mutation must not be retried blindly.
    CommittedWithoutInvalidation(InvalidationError),
    /// An owned input was already consumed.
    InputConsumed,
}

/// Explicit execution and mapping storage for a normal RPC mutation.
pub struct RpcMutationMemory<E, Backend, R>
where
    E: Send + 'static,
    Backend: Send + 'static,
    R: Send + Sync + 'static,
{
    construction: crate::EffectConstruction<R, RpcMutationError<E, Backend>>,
    cleanup: crate::PreparedCleanupConfig<RpcMutationError<E, Backend>>,
    client: crate::EffectConstruction<R, RpcClientError<E, Backend>>,
    execution: crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
    channel_environment: Arc<()>,
}
impl<E, Backend, R> RpcMutationMemory<E, Backend, R>
where
    E: Send + 'static,
    Backend: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Errors
    ///
    /// Returns checked ownership refusal while retaining the supplied memory
    /// authorities. No query or RPC is executed.
    pub fn try_new(
        construction: &crate::EffectConstruction<R, RpcMutationError<E, Backend>>,
        cleanup: &crate::PreparedCleanupConfig<RpcMutationError<E, Backend>>,
        client: &crate::EffectConstruction<R, RpcClientError<E, Backend>>,
        execution: &crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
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
}

/// A mutation invalidates dependent local queries only after a successful
/// typed reply. Local invalidation is not a distributed durability record.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `Backend`: Backend-specific error or provider type.
pub struct RpcMutationAtom<Q, A, E, Backend>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    client: RpcClient<Q, A, E, Backend>,
    registry: InvalidationRegistry,
    affected: super::InvalidationKeys,
}

impl<Q, A, E, Backend> RpcMutationAtom<Q, A, E, Backend>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    /// Construct a `RpcMutationAtom` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `Backend`: Backend-specific error or provider type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    ///
    /// # Parameters
    /// - `client` (`RpcClient<Q, A, E, Backend>`): Client capability used to submit or observe the remote call.
    /// - `registry` (`InvalidationRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `affected` (`impl IntoIterator<Item = InvalidationKey>`): The affected supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns selected key-buffer normalization failure (`NoSlot` for excess
    /// distinct keys or `Closed` for unavailable scratch). No RPC or invalidation
    /// is executed.
    pub fn new(
        client: RpcClient<Q, A, E, Backend>,
        registry: InvalidationRegistry,
        affected: impl IntoIterator<Item = InvalidationKey>,
        keys: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Result<Self, crate::memory::MemoryError> {
        Self::new_with_memory(client, registry, affected, keys)
    }

    /// Normalize the affected-key snapshot in caller-provisioned storage.
    ///
    /// # Errors
    ///
    /// Returns selected key-buffer normalization failure (`NoSlot` for excess
    /// distinct keys or `Closed` for unavailable scratch). No RPC or invalidation
    /// is executed.
    pub fn new_with_memory(
        client: RpcClient<Q, A, E, Backend>,
        registry: InvalidationRegistry,
        affected: impl IntoIterator<Item = InvalidationKey>,
        keys: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            client,
            registry,
            affected: super::InvalidationKeys::from_iter_in(affected, keys)?,
        })
    }

    /// Preserve the acknowledged-remote boundary while using caller-funded
    /// RPC cleanup and mapping controls. Local invalidation errors after that
    /// boundary remain `CommittedWithoutInvalidation`.
    pub fn execute_with_storage<R>(
        &self,
        memory: &RpcMutationMemory<E, Backend, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcMutationError<E, Backend>, R>
    where
        R: HasRpcChannel + Send + Sync + 'static,
        R::Channel: RpcChannel<Error = Backend>,
    {
        if !self.registry.has_stored_invalidation() {
            return Effect::construction_refused(
                &memory.construction,
                crate::memory::MemoryError::MissingRuntimeStorage,
            );
        }
        let retained = (|| {
            Ok::<_, crate::memory::MemoryError>((
                self.registry.try_clone()?,
                self.affected.try_clone()?,
                memory.cleanup.try_clone()?,
            ))
        })();
        let (registry, affected, cleanup) = match retained {
            Ok(retained) => retained,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        let client = self.client.call(
            &memory.client,
            &memory.execution,
            Arc::clone(&memory.channel_environment),
            request,
            call,
            metadata,
        );
        let invalidation = registry.invalidate_keys(mutation_keys(affected));
        for source_bound in [client.cleanup_bound(), invalidation.cleanup_bound()] {
            let Some(source_bound) = source_bound else {
                return Effect::construction_refused(
                    &memory.construction,
                    crate::memory::MemoryError::UnsupportedRunContract,
                );
            };
            if let Err(error) = crate::PreparedExitMapper::validate_bound(&cleanup, source_bound) {
                return Effect::construction_refused(&memory.construction, error);
            }
        }
        let bound = cleanup.retained_entries();
        let on_capacity = memory.construction.on_capacity;
        crate::effect_future! {exit_with_context;storage:&memory.construction,
            body:move |environment:Arc<R>,native:crate::NativeContext| {
                let admitted=(|| {
                    let context=native.into_admitted()?;
                    let client_context=context.try_capture()?;
                    let invalidation_context=context.try_capture()?;
                    let client_mapper=crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let invalidation_mapper=crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let pool=context.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let client_terminal=crate::internal::runtime::PreparedNestedReservation::<A,RpcClientError<E,Backend>>::reserve(pool)?;
                    let invalidation_terminal=crate::internal::runtime::PreparedNestedReservation::<Option<crate::PublishReport>,InvalidationError>::reserve(pool)?;
                    Ok::<_,crate::memory::MemoryError>((client_mapper,invalidation_mapper,client_terminal,invalidation_terminal,client.try_clone_recipe()?,invalidation.try_clone_recipe()?,context,client_context,invalidation_context))
                })();
                async move {
                    let (client_mapper,invalidation_mapper,client_terminal,invalidation_terminal,client,invalidation,context,client_context,invalidation_context)=match admitted {
                        Ok(admitted)=>admitted,Err(error)=>return crate::Exit::Fail(on_capacity(error)),
                    };
                    let outcome=crate::internal::runtime::evaluate_context_reserved(&context,client_terminal,
                        |finish|client.execute(Arc::clone(&environment),client_context,finish)).await;
                    let value=match crate::effect_future! {exit_mapper_map;mapper:client_mapper,outcome:outcome,on_error:RpcMutationError::Client,}.into_failure() {
                        Ok(value)=>value,Err(failure)=>return failure,
                    };
                    let outcome=crate::internal::runtime::evaluate_context_reserved(&context,invalidation_terminal,
                        |finish|invalidation.execute(environment,invalidation_context,finish)).await;
                    match crate::effect_future! {exit_mapper_map;mapper:invalidation_mapper,outcome:outcome,on_error:RpcMutationError::CommittedWithoutInvalidation,}.into_failure() {
                        Ok(_)=>crate::Exit::Success(value),Err(failure)=>failure,
                    }
                }
            },
        }.with_cleanup_bound(Some(bound))
    }

    /// Execute the selected typed operation using its declared environment capabilities.
    ///
    /// # Type parameters
    /// - `Backend`: Backend-specific error or provider type.
    /// - `R`: Environment type. Additional bound: `HasRpcChannel + Send + Sync + 'static`. Additional bound: `:Channel: RpcChannel<Error = Backend>`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    ///
    /// # Parameters
    /// - `request` (`Q`): The typed request to process.
    /// - `call` (`RpcCallId`): Identity and contents of the selected RPC call.
    /// - `metadata` (`BTreeMap<Arc<str>, Arc<str>>`): Version, identity, or protection data associated with the payload.
    ///
    /// # Returns
    /// Type: `Effect<A, RpcMutationError<E, Backend>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn execute<R>(
        &self,
        memory: &RpcMutationMemory<E, Backend, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcMutationError<E, Backend>, R>
    where
        R: HasRpcChannel + Send + Sync + 'static,
        R::Channel: RpcChannel<Error = Backend>,
    {
        self.execute_with_storage(memory, request, call, metadata)
    }
}

#[derive(Debug)]
/// A remote mutation result that preserves middleware failure after a committed reply.
///
/// # Type parameters
/// - `DomainError`: Expected domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `MiddlewareError`: Error produced by the middleware layer.
pub enum RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError> {
    /// Retaining local bounded allocation authority was refused before the call.
    Memory(crate::memory::MemoryError),
    /// The client could not complete or decode the call. Retains the `RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>` detail.
    Client(RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>),
    /// The remote mutation was acknowledged and local invalidation completed,
    /// but the response transform failed. Retrying the mutation is unsafe
    /// unless its own idempotency contract permits it.
    CommittedWithMiddlewareFailure(MiddlewareError),
    /// The write committed, but publishing its invalidation failed. Retains the `InvalidationError` detail.
    CommittedWithoutInvalidation(InvalidationError),
    /// An owned input was already consumed.
    InputConsumed,
}

/// Caller-selected controls for acknowledgement, invalidation and the final middleware
/// transformation.
///
/// Its after policy maps late storage refusal into the existing committed-with-middleware-
/// failure channel.
pub struct RpcMiddlewareMutationMemory<DomainError, Backend, MiddlewareError, R>
where
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    construction: crate::EffectConstruction<
        R,
        RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>,
    >,
    cleanup: crate::PreparedCleanupConfig<
        RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>,
    >,
    middleware: crate::rpc::RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>,
    after_capacity: fn(crate::memory::MemoryError) -> MiddlewareError,
}
impl<DomainError, Backend, MiddlewareError, R>
    RpcMiddlewareMutationMemory<DomainError, Backend, MiddlewareError, R>
where
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Errors
    ///
    /// Returns checked ownership refusal while retaining the supplied memory
    /// authorities. No query or RPC is executed.
    pub fn try_new(
        construction: &crate::EffectConstruction<
            R,
            RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>,
        >,
        cleanup: &crate::PreparedCleanupConfig<
            RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>,
        >,
        middleware: &crate::rpc::RpcClientMiddlewareMemory<
            DomainError,
            Backend,
            MiddlewareError,
            R,
        >,
        after: &crate::EffectConstruction<R, MiddlewareError>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            construction: construction.try_clone()?,
            cleanup: cleanup.try_clone()?,
            middleware: middleware.try_clone()?,
            after_capacity: after.on_capacity,
        })
    }
}

/// A reactive atom whose remote writes pass through RPC middleware before invalidation.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `Raw`: Encoded representation type.
/// - `A`: Application value type.
/// - `DomainError`: Expected domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `MiddlewareError`: Error produced by the middleware layer.
/// - `R`: Environment type.
pub struct RpcMiddlewareMutationAtom<Q, Raw, A, DomainError, Backend, MiddlewareError, R>
where
    Q: Send + 'static,
    Raw: Send + 'static,
    A: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    client: RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>,
    registry: InvalidationRegistry,
    affected: super::InvalidationKeys,
}

impl<Q, Raw, A, DomainError, Backend, MiddlewareError, R>
    RpcMiddlewareMutationAtom<Q, Raw, A, DomainError, Backend, MiddlewareError, R>
where
    Q: Send + 'static,
    Raw: Send + 'static,
    A: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    /// Construct a `RpcMiddlewareMutationAtom` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `Raw`: Encoded representation type.
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `client` (`RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>`): Client capability used to submit or observe the remote call.
    /// - `registry` (`InvalidationRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `affected` (`impl IntoIterator<Item = InvalidationKey>`): The affected supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns selected key-buffer normalization failure (`NoSlot` for excess
    /// distinct keys or `Closed` for unavailable scratch). No RPC or invalidation
    /// is executed.
    pub fn new(
        client: RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>,
        registry: InvalidationRegistry,
        affected: impl IntoIterator<Item = InvalidationKey>,
        keys: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Result<Self, crate::memory::MemoryError> {
        Self::new_with_memory(client, registry, affected, keys)
    }

    /// Normalize the affected-key snapshot into caller-provisioned storage.
    ///
    /// # Errors
    ///
    /// Returns selected key-buffer normalization failure (`NoSlot` for excess
    /// distinct keys or `Closed` for unavailable scratch). No RPC or invalidation
    /// is executed.
    pub fn new_with_memory(
        client: RpcClientMiddleware<Q, Raw, A, DomainError, Backend, MiddlewareError, R>,
        registry: InvalidationRegistry,
        affected: impl IntoIterator<Item = InvalidationKey>,
        keys: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            client,
            registry,
            affected: super::InvalidationKeys::from_iter_in(affected, keys)?,
        })
    }

    /// Preserve remote acknowledgement -> local invalidation -> after ordering
    /// while admitting mapping and terminal controls before the first phase.
    pub fn execute_with_storage(
        &self,
        memory: &RpcMiddlewareMutationMemory<DomainError, Backend, MiddlewareError, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>, R> {
        if !self.registry.has_stored_invalidation() {
            return Effect::construction_refused(
                &memory.construction,
                crate::memory::MemoryError::MissingRuntimeStorage,
            );
        }
        let retained = (|| {
            Ok::<_, crate::memory::MemoryError>((
                self.registry.try_clone()?,
                self.affected.try_clone()?,
                memory.cleanup.try_clone()?,
            ))
        })();
        let (registry, affected, cleanup) = match retained {
            Ok(retained) => retained,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        let client = self
            .client
            .call_raw_with_storage(&memory.middleware, request, call, metadata);
        let invalidation = registry.invalidate_keys(mutation_keys(affected));
        for source_bound in [client.cleanup_bound(), invalidation.cleanup_bound()] {
            let Some(source_bound) = source_bound else {
                return Effect::construction_refused(
                    &memory.construction,
                    crate::memory::MemoryError::UnsupportedRunContract,
                );
            };
            if let Err(error) = crate::PreparedExitMapper::validate_bound(&cleanup, source_bound) {
                return Effect::construction_refused(&memory.construction, error);
            }
        }
        let after = match self.client.after_handler() {
            Ok(after) => after,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        let after_capacity = memory.after_capacity;
        let bound = cleanup.retained_entries();
        let on_capacity = memory.construction.on_capacity;
        crate::effect_future! {exit_with_context;storage:&memory.construction,
            body:move |environment:Arc<R>,native:crate::NativeContext| {
                let admitted=(|| {
                    let context=native.into_admitted()?;
                    let client_context=context.try_capture()?;
                    let invalidation_context=context.try_capture()?;
                    let client_mapper=crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let invalidation_mapper=crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let after_context=context.try_capture()?;
                    let after_mapper=crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let pool=context.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let client_terminal=crate::internal::runtime::PreparedNestedReservation::<Raw,RpcClientMiddlewareError<DomainError,Backend,MiddlewareError>>::reserve(pool)?;
                    let invalidation_terminal=crate::internal::runtime::PreparedNestedReservation::<Option<crate::PublishReport>,InvalidationError>::reserve(pool)?;
                    let after_terminal=crate::internal::runtime::PreparedNestedReservation::<A,MiddlewareError>::reserve(pool)?;
                    Ok::<_,crate::memory::MemoryError>((client_mapper,invalidation_mapper,after_mapper,client_terminal,invalidation_terminal,after_terminal,client.try_clone_recipe()?,invalidation.try_clone_recipe()?,cleanup.try_clone()?,after.try_clone()?,context,client_context,invalidation_context,after_context))
                })();
                async move {
                    let (client_mapper,invalidation_mapper,after_mapper,client_terminal,invalidation_terminal,after_terminal,client,invalidation,cleanup,after,context,client_context,invalidation_context,after_context)=match admitted {
                        Ok(admitted)=>admitted,Err(error)=>return crate::Exit::Fail(on_capacity(error)),
                    };
                    let outcome=crate::internal::runtime::evaluate_context_reserved(&context,client_terminal,
                        |finish|client.execute(Arc::clone(&environment),client_context,finish)).await;
                    let response=match crate::effect_future! {exit_mapper_map;mapper:client_mapper,outcome:outcome,on_error:RpcMiddlewareMutationError::Client,}.into_failure() {
                        Ok(response)=>response,Err(failure)=>return failure,
                    };
                    let outcome=crate::internal::runtime::evaluate_context_reserved(&context,invalidation_terminal,
                        |finish|invalidation.execute(Arc::clone(&environment),invalidation_context,finish)).await;
                    if let Err(failure)=crate::effect_future! {exit_mapper_map;mapper:invalidation_mapper,outcome:outcome,on_error:RpcMiddlewareMutationError::CommittedWithoutInvalidation,}.into_failure::<A>() {
                        return failure;
                    }
                    let program=after.call(response);
                    let validate=program.cleanup_bound().ok_or(crate::memory::MemoryError::UnsupportedRunContract)
                        .and_then(|bound|crate::PreparedExitMapper::validate_bound(&cleanup,bound));
                    if let Err(error)=validate {
                        return crate::Exit::Fail(RpcMiddlewareMutationError::CommittedWithMiddlewareFailure(after_capacity(error)));
                    }
                    let outcome=crate::internal::runtime::evaluate_context_reserved(&context,after_terminal,
                        |finish|program.execute(environment,after_context,finish)).await;
                    crate::effect_future! {exit_mapper_map;mapper:after_mapper,outcome:outcome,on_error:RpcMiddlewareMutationError::CommittedWithMiddlewareFailure,}
                }
            },
        }.with_cleanup_bound(Some(bound))
    }

    /// Execute the selected typed operation using its declared environment capabilities.
    ///
    /// # Type parameters
    /// - `Raw`: Encoded representation type.
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `request` (`Q`): The typed request to process.
    /// - `call` (`RpcCallId`): Identity and contents of the selected RPC call.
    /// - `metadata` (`BTreeMap<Arc<str>, Arc<str>>`): Version, identity, or protection data associated with the payload.
    ///
    /// # Returns
    /// Type: `Effect<A, RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn execute(
        &self,
        memory: &RpcMiddlewareMutationMemory<DomainError, Backend, MiddlewareError, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcMiddlewareMutationError<DomainError, Backend, MiddlewareError>, R> {
        self.execute_with_storage(memory, request, call, metadata)
    }
}
