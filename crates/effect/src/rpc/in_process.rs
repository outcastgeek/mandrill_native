//! Typed in-process RPC invocation.

use super::{RpcChannel, RpcServerError, RpcUnaryServer, RpcWireError};
use crate::Effect;
use crate::encoding::FrameParts;
use crate::{effect, effect_provided};
use std::sync::Arc;

struct InProcessStorage<E: Send + 'static, R: Send + Sync + 'static> {
    channel: crate::EffectConstruction<(), RpcServerError<E>>,
    server: crate::EffectConstruction<R, RpcServerError<E>>,
    cleanup: crate::PreparedCleanupConfig<RpcServerError<E>>,
}

/// Uses the actual encoded client/server machinery without opening a socket.
/// The caller supplies the server's environment, which may itself hold any
/// runtime, scheduler, tracer or backing capability.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
pub struct InProcessRpcChannel<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    server: RpcUnaryServer<Q, A, E, R>,
    environment: Arc<R>,
    storage: Option<InProcessStorage<E, R>>,
}

impl<Q, A, E, R> InProcessRpcChannel<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    #[must_use]
    /// Construct a `InProcessRpcChannel` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `server` (`RpcUnaryServer<Q, A, E, R>`): The server supplied to this operation.
    /// - `environment` (`Arc<R>`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `Self`.
    pub const fn new(server: RpcUnaryServer<Q, A, E, R>, environment: Arc<R>) -> Self {
        Self {
            server,
            environment,
            storage: None,
        }
    }

    /// Retain explicit control storage for the normal encoded server route.
    /// Handler effects must supply their actual structural cleanup bound.
    ///
    /// # Errors
    /// Returns the actual frame or recipe ownership refusal before installing the protocol channel.
    pub fn new_with_storage(
        server: RpcUnaryServer<Q, A, E, R>,
        environment: Arc<R>,
        channel: &crate::EffectConstruction<(), RpcServerError<E>>,
        server_storage: &crate::EffectConstruction<R, RpcServerError<E>>,
        cleanup: &crate::PreparedCleanupConfig<RpcServerError<E>>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            server,
            environment,
            storage: Some(InProcessStorage {
                channel: channel.try_clone()?,
                server: server_storage.try_clone()?,
                cleanup: cleanup.try_clone()?,
            }),
        })
    }

    fn exchange_stored(
        &self,
        request: FrameParts,
        storage: &InProcessStorage<E, R>,
    ) -> Effect<Vec<u8>, RpcServerError<E>> {
        let selected = (|| {
            Ok::<_, crate::memory::MemoryError>((
                storage.server.try_clone()?,
                storage.cleanup.try_clone()?,
            ))
        })();
        let (server_storage, cleanup) = match selected {
            Ok(selected) => selected,
            Err(error) => return Effect::construction_refused(&storage.channel, error),
        };
        let bytes = match request.into_bytes() {
            Ok(bytes) => bytes,
            Err(error) => {
                return crate::effect_from_result! {once;storage:&storage.channel,result:Err(RpcServerError::Wire(RpcWireError::Frame(error))),};
            }
        };
        let pending = crate::internal::destruction::MetadataLock::new(Some(bytes));
        let server = self.server.clone();
        let environment = Arc::clone(&self.environment);
        let bound = cleanup.retained_entries();
        let on_capacity = storage.channel.on_capacity;
        crate::effect_future! {exit_with_context;storage:&storage.channel,
            body:move |_,native:crate::NativeContext| {
                let prepared = (|| {
                    let execution_context = native.admitted()?.try_capture()?;
                    let terminal = crate::internal::runtime::PreparedNestedReservation::<FrameParts,RpcServerError<E>>::reserve(
                        native.admitted()?.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?
                    )?;
                    Ok::<_,crate::memory::MemoryError>((execution_context,terminal,server_storage.try_clone()?,cleanup.try_clone()?))
                })();
                let bytes = if prepared.is_ok() {pending.lock().take()} else {None};
                let server = server.clone();
                let environment = Arc::clone(&environment);
                async move {
                    let (execution_context,terminal,server_storage,cleanup) = match prepared {
                        Ok(prepared) => prepared,
                        Err(error) => return crate::Exit::Fail(on_capacity(error)),
                    };
                    let Some(bytes) = bytes else { return crate::Exit::Fail(RpcServerError::InputConsumed); };
                    let program = server.handle_with_storage(&server_storage,&cleanup,bytes);
                    let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::Exit::Fail(on_capacity(error)) };
                    let outcome = crate::internal::runtime::evaluate_context_reserved(origin,terminal,
                        |finish|program.execute(environment,execution_context,finish)).await;
                    let response = match outcome.into_failure() {
                        Ok(response) => response,
                        Err(failure) => return failure,
                    };
                    native.run_sync(||response.into_bytes().map_err(|error|RpcServerError::Wire(RpcWireError::Frame(error))))
                }
            },
        }.with_cleanup_bound(Some(bound))
    }
}

impl<Q, A, E, R> RpcChannel for InProcessRpcChannel<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Type alias for error in rpc in process.
    type Error = RpcServerError<E>;

    ///
    /// # Parameters
    /// - `request` (`FrameParts`): Typed request submitted to a handler or transport.
    ///
    /// # Returns
    /// Type: `Effect<Vec<u8>, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn exchange(&self, request: FrameParts) -> Effect<Vec<u8>, Self::Error> {
        if let Some(storage) = &self.storage {
            return self.exchange_stored(request, storage);
        }
        let bytes = match request.into_bytes() {
            Ok(bytes) => bytes,
            Err(error) => {
                return crate::effect_from_result! { once; result: Err(RpcServerError::Wire(RpcWireError::Frame(
                    error,
                ))), };
            }
        };
        {
            let __dsl_program = effect_provided! { program: self.server
            .handle(bytes), environment: Arc::clone(&self.environment), };
            effect! { let response = __dsl_program.clone()?; {
                crate::effect_from_result! { once; result: response
                        .into_bytes()
                        .map_err(|error| RpcServerError::Wire(RpcWireError::Frame(error))), }
            }? }
        }
    }
}
