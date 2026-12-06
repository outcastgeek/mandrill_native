//! Typed RPC calls over an injected session capability.

use super::{
    RpcCallId, RpcEnvelope, RpcEnvelopeKind, RpcEnvelopePolicy, RpcOperation, RpcWireError,
};
use crate::encoding::{FrameDecodeFailure, FrameDecoder, FrameParts};
use crate::{Effect, SchemaIssue, Semaphore, SemaphoreError, effect_resource};
use std::collections::BTreeMap;
use std::marker::PhantomData;
use std::num::NonZeroUsize;
use std::sync::Arc;

type RequestInput<Q> =
    crate::internal::destruction::MetadataLock<Option<(Q, BTreeMap<Arc<str>, Arc<str>>)>>;
type TransportInput<Q, E, Backend> = crate::internal::destruction::MetadataLock<
    Option<(
        (Q, BTreeMap<Arc<str>, Arc<str>>),
        crate::PreparedExitMapper<RpcClientError<E, Backend>>,
        crate::internal::runtime::PreparedNestedReservation<Vec<u8>, Backend>,
    )>,
>;

type AcquiredCallEffect<Q, E, Backend, R> =
    Effect<(TransportInput<Q, E, Backend>, crate::SemaphorePermit), RpcClientError<E, Backend>, R>;

/// A unary transport capability.
///
/// An implementation may use a socket, a local loopback session or another
/// runtime, but must complete one exchange with the full encoded response frame
/// or return its own typed transport error. It must make cancellation of an in-
/// flight exchange observable according to its provider contract; the core
/// never starts an ambient runtime.
pub trait RpcChannel: Send + Sync + 'static {
    /// Provider-specific failure type returned by this capability.
    type Error: Send + 'static;
    /// # Parameters
    /// - `request` (`FrameParts`): The typed request to process.
    ///
    /// # Returns
    /// Type: `Effect<Vec<u8>, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn exchange(&self, request: FrameParts) -> Effect<Vec<u8>, Self::Error>;
}

/// Selects the RPC channel used for typed client calls.
#[crate::__private::derive_arc_capability(generic = RpcChannel)]
pub trait HasRpcChannel {
    /// RPC channel selected by this environment.
    type Channel: RpcChannel;
    /// # Returns
    /// Type: `Arc<Self::Channel>`.
    fn rpc_channel(&self) -> Arc<Self::Channel>;
}

#[derive(Debug)]
/// A transport, wire, or typed reply failure observed by an RPC client.
///
/// # Type parameters
/// - `E`: Domain-error type.
/// - `Backend`: Backend-specific error or provider type.
pub enum RpcClientError<E, Backend> {
    /// The application’s expected domain operation failed. Retains the `E` detail.
    Domain(E),
    /// The request failed its declared schema validation. Retains the `SchemaIssue` detail.
    RequestSchema(SchemaIssue),
    /// The response failed its declared schema validation. Retains the `SchemaIssue` detail.
    ResponseSchema(SchemaIssue),
    /// RPC framing or envelope validation failed. Retains the `RpcWireError` detail.
    Wire(RpcWireError),
    /// The request may have reached the server and committed. Reconcile by
    /// the stable call ID before retrying a mutation.
    UncertainTransport {
        /// Identity of the RPC call. Type: `RpcCallId`.
        call: RpcCallId,
        /// The underlying failure or provider cause. Type: `Backend`.
        source: Backend,
    },
    /// The provider rejected work before accepting ownership. Retains the `SemaphoreError` detail.
    Admission(SemaphoreError),
    /// The required response is missing.
    MissingResponse,
    /// Unexpected additional responses were present.
    ExtraResponses,
    /// The correlation differs from the required or recorded value.
    CorrelationMismatch,
    /// The operation differs from the required or recorded value.
    OperationMismatch,
    /// The received response kind is invalid in the current protocol state. Retains the `RpcEnvelopeKind` detail.
    UnexpectedResponseKind(RpcEnvelopeKind),
    /// An owned input was already consumed.
    InputConsumed,
}

/// Admission is scoped to this client instance. The caller chooses its exact
/// capacity; shared cross-process admission requires a stronger capability.
/// The transport remains entirely in R.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `Backend`: Backend-specific error or provider type.
pub struct RpcClient<Q, A, E, Backend>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    operation: RpcOperation<Q, A, E>,
    policy: RpcEnvelopePolicy,
    admission: Semaphore,
    _backend: PhantomData<fn() -> Backend>,
}

impl<Q, A, E, Backend> RpcClient<Q, A, E, Backend>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    /// Returns the actual ownership refusal if the existing regional controls cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            operation: self.operation.clone(),
            policy: self.policy,
            admission: self.admission.try_clone()?,
            _backend: PhantomData,
        })
    }
}

impl<Q, A, E, Backend> RpcClient<Q, A, E, Backend>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    /// Construct a `RpcClient` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `Backend`: Backend-specific error or provider type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    ///
    /// # Parameters
    /// - `operation` (`RpcOperation<Q, A, E>`): Typed operation definition or callback selected for execution.
    /// - `policy` (`RpcEnvelopePolicy`): The caller-supplied behavior policy.
    /// - `maximum_in_flight` (`NonZeroUsize`): The maximum in flight supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    /// Returns the actual semaphore state, waiter-storage, or selected capacity refusal before accepting calls.
    pub fn new(
        operation: RpcOperation<Q, A, E>,
        policy: RpcEnvelopePolicy,
        maximum_in_flight: NonZeroUsize,
        memory: &crate::SemaphoreMemory,
    ) -> Result<Self, SemaphoreError> {
        Self::new_with_memory(operation, policy, maximum_in_flight, memory)
    }

    /// Construct the normal client with caller-funded admission state and
    /// waiter storage. `maximum_in_flight` remains the issued permit count;
    /// the memory descriptor must physically accommodate it. An exhausted
    /// instance descriptor refuses before this client accepts any call.
    ///
    /// # Errors
    /// Returns the actual semaphore state, waiter-storage, or selected capacity refusal before accepting calls.
    pub fn new_with_memory(
        operation: RpcOperation<Q, A, E>,
        policy: RpcEnvelopePolicy,
        maximum_in_flight: NonZeroUsize,
        memory: &crate::SemaphoreMemory,
    ) -> Result<Self, SemaphoreError> {
        let admission = Semaphore::new_with_memory(maximum_in_flight.get(), memory)?;
        Ok(Self {
            operation,
            policy,
            admission,
            _backend: PhantomData,
        })
    }

    fn acquire_call_with_storage<R>(
        storage: &crate::EffectConstruction<R, RpcClientError<E, Backend>>,
        request: crate::memory::SharedFrameValue<RequestInput<Q>>,
        admission: Semaphore,
        acquisition_translation: crate::PreparedCleanupConfig<RpcClientError<E, Backend>>,
    ) -> AcquiredCallEffect<Q, E, Backend, R>
    where
        R: Send + Sync + 'static,
    {
        let on_capacity = storage.on_capacity;
        crate::effect_future! {exit_with_context;storage:storage,
            body:move |environment:Arc<R>,native:crate::NativeContext| {
                let admitted = (|| {
                    let execution_context = native.admitted()?.try_capture()?;
                    let permit_errors = crate::PreparedExitMapper::admit_bounded(&acquisition_translation, 0)?;
                    let transport_errors = crate::effect_future! {exit_mapper_admit;cleanup:&acquisition_translation,}?;
                    let pool = native.admitted()?.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let permit_terminal = crate::internal::runtime::PreparedNestedReservation::<crate::SemaphorePermit,SemaphoreError>::reserve(pool)?;
                    let transport_terminal = crate::internal::runtime::PreparedNestedReservation::<Vec<u8>,Backend>::reserve(pool)?;
                    let input = request.value().lock().take();
                    Ok::<_,crate::memory::MemoryError>((execution_context,permit_errors,transport_errors,permit_terminal,transport_terminal,input,crate::effect_permit! { acquire; semaphore: &admission, count: NonZeroUsize::MIN, }))
                })();
                async move {
                    let (execution_context,permit_errors,transport_errors,permit_terminal,transport_terminal,input,permit) = match admitted {
                        Ok(admitted) => admitted,
                        Err(error) => return crate::Exit::Fail(on_capacity(error)),
                    };
                    let Some(input) = input else { return crate::Exit::Fail(RpcClientError::InputConsumed); };
                    let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::Exit::Fail(on_capacity(error)) };
                    let acquired = crate::internal::runtime::evaluate_context_reserved(origin,permit_terminal,
                        |finish| permit.execute(environment,execution_context,finish)).await;
                    match crate::effect_future! {exit_mapper_map;mapper:permit_errors,outcome:acquired,on_error:RpcClientError::Admission,}.into_failure() {
                        Ok(permit) => crate::Exit::Success((crate::internal::destruction::MetadataLock::new(Some((input,transport_errors,transport_terminal))),permit)),
                        Err(failure) => failure,
                    }
                }
            },
        }
    }

    /// Invoke with caller-funded permit ownership and typed cleanup admission.
    /// Cleanup capacity is reserved before consuming input or waiting for a
    /// permit. Wire codecs and the selected channel retain their own storage
    /// contracts; this does not make those provider allocations regional.
    /// A channel effect with an unknown or oversized cleanup tail is refused
    /// before it is polled, preserving all retained transport failures.
    pub fn call_with_storage<R>(
        &self,
        storage: &crate::EffectConstruction<R, RpcClientError<E, Backend>>,
        execution: &crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
        channel_environment: Arc<()>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcClientError<E, Backend>, R>
    where
        R: HasRpcChannel + Send + Sync + 'static,
        R::Channel: RpcChannel<Error = Backend>,
    {
        let request = match storage.capture(crate::internal::destruction::MetadataLock::new(Some(
            (request, metadata),
        ))) {
            Ok(request) => request,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let admission = match self.admission.try_clone() {
            Ok(admission) => admission,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let selected = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let translation = match execution
            .cleanup_config()
            .and_then(super::super::cleanup_failures::PreparedCleanupConfig::try_clone)
        {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let acquisition_translation = match translation.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        let acquire =
            Self::acquire_call_with_storage(storage, request, admission, acquisition_translation);
        let binding = effect_resource! {binding_future;storage:storage,acquire:acquire,
            release: |(_,mut permit),_,_,_| {
                std::future::ready(match permit.release_now() {
                    Ok(_) => crate::Exit::Success(()),
                    Err(error) => crate::Exit::Fail(RpcClientError::Admission(error)),
                })
            },
        };
        let operation = self.operation.clone();
        let policy = self.policy;
        effect_resource! {use;storage:storage,execution:execution,binding:binding,
            body: move |resource| {
                let operation = operation.clone();
                let call = call.clone();
                let channel_environment = Arc::clone(&channel_environment);
                let translation = match translation.try_clone() {
                    Ok(cleanup) => cleanup,
                    Err(error) => return Effect::construction_refused(&selected,error),
                };
                crate::effect_future! {exit_with_context;storage:&selected,
                    body:move |environment:Arc<R>,native:crate::NativeContext| {
                        let resource = (|| Ok::<_, crate::memory::MemoryError>((
                            native.admitted()?.try_capture()?, resource.try_clone()?, translation.try_clone()?,
                        )))();
                        let operation = operation.clone();
                        let call = call.clone();
                        let channel_environment = Arc::clone(&channel_environment);
                        async move {
                            let (execution_context,resource,translation) = match resource {
                                Ok(resource) => resource,
                                Err(error) => return crate::Exit::Fail(on_capacity(error)),
                            };
                            let input = match resource.with(|(input,_)| input.lock().take()) {
                                Ok(Some(input)) => input,
                                Ok(None) => return crate::Exit::Fail(RpcClientError::InputConsumed),
                                Err(defect) => return crate::Exit::Die(defect),
                            };
                            let ((request,metadata),transport_errors,transport_terminal) = input;
                            let frame = native.run_sync(|| {
                                encode_request(&operation, &request, &call, metadata, policy)
                            });
                            let frame = match frame.into_failure() {
                                Ok(frame) => frame,
                                Err(failure) => return failure,
                            };
                            let transport = environment.rpc_channel().exchange(frame);
                            let Some(source_bound) = transport.cleanup_bound() else {
                                return crate::Exit::Fail(on_capacity(crate::memory::MemoryError::UnsupportedRunContract));
                            };
                            if let Err(error) = crate::PreparedExitMapper::validate_bound(&translation,source_bound) {
                                return crate::Exit::Fail(on_capacity(error));
                            }
                            let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::Exit::Fail(on_capacity(error)) };
                            let transported = crate::internal::runtime::evaluate_context_reserved(origin,transport_terminal,
                                |finish|transport.execute(channel_environment,execution_context,finish)).await;
                            let bytes = match crate::effect_future! {exit_mapper_map;mapper:transport_errors,outcome:transported,on_error:|source|RpcClientError::UncertainTransport{call:call.clone(),source},}.into_failure() {
                                Ok(bytes) => bytes,
                                Err(failure) => return failure,
                            };
                            native.run_sync(||decode_response(&operation,&call,&bytes,policy))
                        }
                    },
                }
            },
        }
    }

    /// Invoke the typed operation through its selected channel or handler.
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
    /// Type: `Effect<A, RpcClientError<E, Backend>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn call<R>(
        &self,
        storage: &crate::EffectConstruction<R, RpcClientError<E, Backend>>,
        execution: &crate::PreparedScopedExecution<RpcClientError<E, Backend>>,
        channel_environment: Arc<()>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcClientError<E, Backend>, R>
    where
        R: HasRpcChannel + Send + Sync + 'static,
        R::Channel: RpcChannel<Error = Backend>,
    {
        self.call_with_storage(
            storage,
            execution,
            channel_environment,
            request,
            call,
            metadata,
        )
    }
}

fn encode_request<Q, A, E, Backend>(
    operation: &RpcOperation<Q, A, E>,
    request: &Q,
    call: &RpcCallId,
    metadata: BTreeMap<Arc<str>, Arc<str>>,
    policy: RpcEnvelopePolicy,
) -> Result<FrameParts, RpcClientError<E, Backend>>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    let payload = operation
        .request_codec()
        .encode_ref(request)
        .map_err(RpcClientError::RequestSchema)?;
    crate::schema::internal::parser::check_limits(&payload, &operation.limits())
        .map_err(RpcClientError::RequestSchema)?;
    RpcEnvelope {
        operation: operation.spec().id.clone(),
        version: operation.spec().version,
        call: call.clone(),
        kind: RpcEnvelopeKind::Request,
        sequence: None,
        payload,
        metadata,
    }
    .encode(policy)
    .map_err(RpcClientError::Wire)
}

///
/// # Type parameters
/// - `Q`: Request payload type. Additional bound: `Send + 'static`.
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `Backend`: Backend-specific error or provider type. Additional bound: `Send + 'static`.
///
/// # Parameters
/// - `operation` (`&RpcOperation<Q, A, E>`): Typed operation definition or callback selected for execution.
/// - `call` (`&RpcCallId`): Identity and contents of the selected RPC call.
/// - `bytes` (`&[u8]`): Encoded bytes to validate, decode, write, or transfer.
/// - `policy` (`RpcEnvelopePolicy`): The caller-supplied behavior policy.
///
/// # Returns
/// Type: `Result<A, RpcClientError<E, Backend>>`.
fn decode_response<Q, A, E, Backend>(
    operation: &RpcOperation<Q, A, E>,
    call: &RpcCallId,
    bytes: &[u8],
    policy: RpcEnvelopePolicy,
) -> Result<A, RpcClientError<E, Backend>>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    Backend: Send + 'static,
{
    let mut decoder = FrameDecoder::new(policy.frame);
    let frames = decoder
        .push(bytes)
        .map_err(|FrameDecodeFailure { error, .. }| {
            RpcClientError::Wire(RpcWireError::Frame(error))
        })?;
    decoder
        .finish()
        .map_err(|error| RpcClientError::Wire(RpcWireError::Frame(error)))?;
    let mut frames = frames.into_iter();
    let Some(first) = frames.next() else {
        return Err(RpcClientError::MissingResponse);
    };
    if frames.next().is_some() {
        return Err(RpcClientError::ExtraResponses);
    }
    let response = RpcEnvelope::decode(&first, policy).map_err(RpcClientError::Wire)?;
    if response.call != *call {
        return Err(RpcClientError::CorrelationMismatch);
    }
    if response.operation != operation.spec().id || response.version != operation.spec().version {
        return Err(RpcClientError::OperationMismatch);
    }
    match response.kind {
        RpcEnvelopeKind::Success => {
            crate::schema::internal::parser::check_limits(&response.payload, &operation.limits())
                .map_err(RpcClientError::ResponseSchema)?;
            operation
                .success_codec()
                .decode_ref(&response.payload)
                .map_err(RpcClientError::ResponseSchema)
        }
        RpcEnvelopeKind::DomainError => {
            crate::schema::internal::parser::check_limits(&response.payload, &operation.limits())
                .map_err(RpcClientError::ResponseSchema)?;
            let error = operation
                .error_codec()
                .decode_ref(&response.payload)
                .map_err(RpcClientError::ResponseSchema)?;
            Err(RpcClientError::Domain(error))
        }
        kind @ (RpcEnvelopeKind::Request
        | RpcEnvelopeKind::StreamChunk
        | RpcEnvelopeKind::StreamEnd
        | RpcEnvelopeKind::Acknowledge
        | RpcEnvelopeKind::Cancel) => Err(RpcClientError::UnexpectedResponseKind(kind)),
    }
}

#[cfg(test)]
/// The ordinary encoded RPC route uses the caller-selected admission controls.
mod stored_tests;
