//! Service-producing middleware whose acquisition scope encloses handler or serving execution.

use crate::internal::scoped_body::ScopedBody;
use crate::{Effect, Exit, Scope};
use crate::{effect_provide_some, effect_sync};
use std::future::Future;
use std::sync::Arc;

/// Failure at the service acquisition boundary or in the connected handler.
/// Defects, interruption and cleanup retain the enclosing Effect's separate channels.
#[derive(Debug)]
pub enum RpcServiceMiddlewareError<MiddlewareError, HandlerError> {
    /// Acquisition or a service-resource finalizer failed.
    Acquire(MiddlewareError),
    /// The connected handler or complete streaming serving operation failed.
    Handler(HandlerError),
}
/// Keep the streaming provider failure nested in its original handler channel.
type StreamingMiddlewareError<E, H, T> =
    RpcServiceMiddlewareError<E, super::RpcStreamServerError<H, T>>;
/// Borrowed execution resources for middleware acquisition and its complete operation.
pub struct RpcServiceMiddlewareExecution<'a, R, E: Send + 'static, H: Send + 'static> {
    /// Construction storage for the combined middleware and handler failure channel.
    pub storage: &'a crate::EffectConstruction<R, RpcServiceMiddlewareError<E, H>>,
    /// Scoped execution for the combined middleware and handler failure channel.
    pub execution: &'a crate::PreparedScopedExecution<RpcServiceMiddlewareError<E, H>>,
    /// Construction storage for service acquisition.
    pub acquisition_storage: &'a crate::EffectConstruction<R, E>,
    /// Scoped execution for service acquisition.
    pub acquisition_execution: &'a crate::PreparedScopedExecution<E>,
}

/// Serving resources and accepted session whose lifetime is enclosed by service acquisition.
pub struct RpcServiceMiddlewareStreamOptions<
    'a,
    L,
    H: Send + 'static,
    Session: super::RpcStreamSession,
> {
    /// Construction storage for the streaming handler.
    pub storage: &'a crate::EffectConstruction<L, super::RpcStreamServerError<H, Session::Error>>,
    /// Scoped execution for the streaming handler.
    pub execution:
        &'a crate::PreparedScopedExecution<super::RpcStreamServerError<H, Session::Error>>,
    /// Protocol policy used by the streaming server.
    pub policy: super::RpcEnvelopePolicy,
    /// Accepted session served to completion under the middleware scope.
    pub accepted: Arc<Session>,
}

/// A lazy service-producing description.
///
/// Its primary environment R supplies both acquisition and execution
/// capabilities; `apply` explicitly connects the service to the handler
/// environment. Payloads are moved, and the service is shared only for
/// environment projection.
///
/// ```
/// use effect::{Effect, rpc_middleware};
/// use effect::rpc::RpcServiceMiddleware;
/// use effect::rpc::RpcServiceMiddlewareError;
/// fn operation(
///     storage: &effect::EffectConstruction<(), RpcServiceMiddlewareError<(), ()>>,
///     execution: &effect::PreparedScopedExecution<RpcServiceMiddlewareError<(), ()>>,
///     acquisition_storage: &effect::EffectConstruction<(), ()>,
///     acquisition_execution: &effect::PreparedScopedExecution<()>,
/// ) -> Effect<i32, RpcServiceMiddlewareError<(), ()>> {
///     let middleware: RpcServiceMiddleware<i32, (), ()> = rpc_middleware! {
///         acquire { Effect::sync(|| 7)? },
///     };
///     middleware.apply(
///         &effect::rpc::RpcServiceMiddlewareExecution {
///             storage, execution, acquisition_storage, acquisition_execution,
///         },
///         |service, _environment| *service,
///         |input: i32| Effect::<i32, (), i32>::service(move |service| input + service),
///         3,
///     )
/// }
/// ```
pub struct RpcServiceMiddleware<
    S: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Acquisition executed under a scope which survives until the corresponding handler finishes.
    acquire: ScopedBody<S, E, R>,
}
impl<S: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for RpcServiceMiddleware<S, E, R>
{
    /// Share the acquisition description without copying a service payload.
    fn clone(&self) -> Self {
        Self {
            acquire: self.acquire.clone(),
        }
    }
}
impl<S: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    RpcServiceMiddleware<S, E, R>
{
    /// Reuse a typed acquisition Effect. Resources bound inside that Effect retain its own
    /// lexical lifetime; use the macro's inline acquire body for handler-owned resource binds.
    #[must_use]
    pub fn new(acquire: Effect<S, E, R>) -> Self {
        Self {
            acquire: ScopedBody::from_effect(acquire),
        }
    }
    /// Generated inline acquisition with a scope owned through the handler's complete execution.
    #[doc(hidden)]
    pub fn from_body<F>(
        factory: impl Fn(crate::__private::MacroContext<E, R>) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Result<S, Exit<S, E>>> + Send + 'static,
    {
        Self {
            acquire: ScopedBody::from_body(factory),
        }
    }
    /// Acquire once, connect to a typed handler environment, then execute and protect cleanup.
    ///
    /// `handler` returns an Effect for its complete operation. For streaming RPC, pass a
    /// callback executing the existing server/protocol `serve` Effect so the acquisition
    /// surrounds the full serving lifetime rather than only producer construction.
    pub fn apply<I, A, H, L>(
        &self,
        resources: &RpcServiceMiddlewareExecution<'_, R, E, H>,
        connect: impl Fn(Arc<S>, &R) -> L + Send + Sync + 'static,
        handler: impl Fn(I) -> Effect<A, H, L> + Send + Sync + 'static,
        input: I,
    ) -> Effect<A, RpcServiceMiddlewareError<E, H>, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        H: Send + 'static,
        L: Send + Sync + 'static,
    {
        let &RpcServiceMiddlewareExecution {
            storage,
            execution,
            acquisition_storage,
            acquisition_execution,
        } = resources;
        let root = match crate::scope::child::Authority::retain(storage, execution) {
            Ok(authority) => authority,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let acquisition = match crate::scope::child::Authority::retain(
            acquisition_storage,
            acquisition_execution,
        ) {
            Ok(authority) => authority,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let acquire = self.acquire.clone();
        let connect = Arc::new(connect);
        let handler = Arc::new(handler);
        let input = effect_sync! {once;body:move||input,};
        crate::effect_scope! {storage:storage,execution:execution,body:move|parent| {
            let cleanup=match parent.prepared_handle().ok_or(crate::memory::MemoryError::MissingRuntimeStorage).and_then(|scope|scope.cleanup_config()).and_then(crate::PreparedCleanupConfig::try_clone) {
                Ok(cleanup)=>cleanup,Err(error)=>return Effect::construction_refused(&root.storage,error),
            };
            let child=Scope::<E>::make_child(&acquisition.storage,&root.storage,&acquisition.execution,parent,RpcServiceMiddlewareError::Acquire);
            let acquire=acquire.clone();let root=match root.try_clone(){Ok(root)=>root,Err(error)=>return Effect::construction_refused(&root.storage,error)};let connect=Arc::clone(&connect);let handler=Arc::clone(&handler);let input=input.clone();
            let construction=match root.try_clone(){Ok(construction)=>construction,Err(error)=>return Effect::construction_refused(&root.storage,error)};
            crate::effect!{bind;storage:&construction.storage,program:child,body:move|scope| {
                let acquired=crate::scope::child::map_program(acquire.evaluate(scope),&root.storage,&cleanup,RpcServiceMiddlewareError::Acquire);
                let root=match root.try_clone(){Ok(root)=>root,Err(error)=>return Effect::construction_refused(&root.storage,error)};let cleanup=match cleanup.try_clone(){Ok(cleanup)=>cleanup,Err(error)=>return Effect::construction_refused(&root.storage,error)};
                let connect=Arc::clone(&connect);let handler=Arc::clone(&handler);let input=input.clone();
                let construction=match root.try_clone(){Ok(construction)=>construction,Err(error)=>return Effect::construction_refused(&root.storage,error)};
                crate::effect!{bind;storage:&construction.storage,program:acquired,body:move|service| {
                    let service=Arc::new(service);let root=match root.try_clone(){Ok(root)=>root,Err(error)=>return Effect::construction_refused(&root.storage,error)};let cleanup=match cleanup.try_clone(){Ok(cleanup)=>cleanup,Err(error)=>return Effect::construction_refused(&root.storage,error)};
                    let connect=Arc::clone(&connect);let handler=Arc::clone(&handler);
                    let construction=match root.try_clone(){Ok(construction)=>construction,Err(error)=>return Effect::construction_refused(&root.storage,error)};
                    crate::effect!{bind;storage:&construction.storage,program:input.clone(),body:move|input| {
                        let connect=Arc::clone(&connect);let service=Arc::clone(&service);
                        let program=effect_provide_some!{program:handler(input),project:move|environment|connect(Arc::clone(&service),environment),};
                        crate::scope::child::map_program(program,&root.storage,&cleanup,RpcServiceMiddlewareError::Handler)
                    },}
                },}
            },}
        },}
    }
}
/// Explicit grouping of existing protocols, preserving all streaming backend/session types.
/// Each registry retains its own conflict validation and handle/serve execution API.
pub struct RpcProtocolGroup<Unary, Streaming> {
    /// Unary registry with its existing typed handling operation.
    pub unary: Unary,
    /// Streaming registry with its existing typed serving operation.
    pub streaming: Streaming,
}

impl<S: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    RpcServiceMiddleware<S, E, R>
{
    /// Wrap an existing unary handler with service acquisition and an explicit combined error
    /// codec. The operation retains request/success codecs, identity and idempotency selector;
    /// acquisition and handler failures use their distinct typed variants on the wire.
    pub fn wrap_handler<Q, A, H, L>(
        &self,
        resources: &RpcServiceMiddlewareExecution<'_, R, E, H>,
        connect: impl Fn(Arc<S>, &R) -> L + Send + Sync + 'static,
        handler: super::RpcHandler<Q, A, H, L>,
        error_codec: crate::PureCodec<RpcServiceMiddlewareError<E, H>, crate::JsonValue>,
    ) -> super::RpcHandler<Q, A, RpcServiceMiddlewareError<E, H>, R>
    where
        Q: Send + 'static,
        A: Send + 'static,
        H: Send + 'static,
        L: Send + Sync + 'static,
    {
        let &RpcServiceMiddlewareExecution {
            storage,
            execution,
            acquisition_storage,
            acquisition_execution,
        } = resources;
        let root = crate::scope::child::Authority::retain(storage, execution);
        let acquisition =
            crate::scope::child::Authority::retain(acquisition_storage, acquisition_execution);
        let operation = handler.operation().with_error_codec(error_codec);
        let handler = Arc::new(handler);
        let middleware = self.clone();
        let connect = Arc::new(connect);
        let on_capacity = storage.on_capacity;
        super::RpcHandler::new(operation, move |input| {
            let connect = Arc::clone(&connect);
            let handler = Arc::clone(&handler);
            let (root, acquisition) = match (&root, &acquisition) {
                (Ok(root), Ok(acquisition)) => (root, acquisition),
                (Err(error), _) | (_, Err(error)) => {
                    return Effect::capacity_refused(*error, on_capacity);
                }
            };
            middleware.apply(
                &RpcServiceMiddlewareExecution {
                    storage: &root.storage,
                    execution: &root.execution,
                    acquisition_storage: &acquisition.storage,
                    acquisition_execution: &acquisition.execution,
                },
                move |service, environment| connect(service, environment),
                move |input| handler.call(input),
                input,
            )
        })
    }

    /// Apply service acquisition around an existing streaming handler's complete serve Effect.
    /// The caller supplies the accepted session and protocol policy; the original server owns
    /// acknowledgement/close while the middleware owner retains its resources until serving
    /// and session cleanup finish. Streaming backend errors remain inside the typed handler variant.
    pub fn serve_stream<Q, C, T, H, L, Session>(
        &self,
        resources: &RpcServiceMiddlewareExecution<
            '_,
            R,
            E,
            super::RpcStreamServerError<H, Session::Error>,
        >,
        connect: impl Fn(Arc<S>, &R) -> L + Send + Sync + 'static,
        handler: super::RpcStreamHandler<Q, C, T, H, L>,
        options: RpcServiceMiddlewareStreamOptions<'_, L, H, Session>,
    ) -> Effect<(), StreamingMiddlewareError<E, H, Session::Error>, R>
    where
        Q: Send + 'static,
        C: Send + 'static,
        T: Send + 'static,
        H: Send + 'static,
        L: Send + Sync + 'static,
        Session: super::RpcStreamSession,
    {
        let RpcServiceMiddlewareStreamOptions {
            storage,
            execution,
            policy,
            accepted,
        } = options;
        let server = Arc::new(super::RpcStreamServer::new(handler, policy));
        let retained = crate::scope::child::Authority::retain(storage, execution);
        let construction = crate::effect_try_sync! {storage:storage,body:move||retained.as_ref().map_err(|error|*error).and_then(crate::scope::child::Authority::try_clone),on_error:storage.on_capacity,};
        self.apply(resources,connect, move |accepted| {
            let input = crate::effect_sync! { once; body: move || accepted, };
            let construction = construction.clone();
            let server = server.clone();
            crate::effect! {
                let construction = construction.clone(); let server = server.clone(); let input = input.clone();
                let authority = construction?;
                let accepted = input?;
                server.serve(&authority.storage, &authority.execution, accepted)?
            }
        }, accepted)
    }
}
