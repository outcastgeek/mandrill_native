//! One caller-selected immutable callback group with checked regional aliases.
use crate::{Request, ServerError};
use effect::memory::{ErasedSharedFrame, MemoryError};
use effect::{Effect, EffectConstruction, WebSocketError};

/// The callback thunk and its erased owner are installed together by `new`.
type Authorize<E, R> =
    fn(&ErasedSharedFrame, &EffectConstruction<R, E>, Request) -> Effect<(), E, R>;

pub(super) struct PolicyCallbacks<E: Send + 'static, R: Send + Sync + 'static> {
    owner: ErasedSharedFrame,
    authorize: Authorize<E, R>,
    socket: fn(&ErasedSharedFrame, &EffectConstruction<R, E>, WebSocketError) -> E,
    native: fn(&ErasedSharedFrame, &EffectConstruction<R, E>, ServerError) -> E,
}
impl<E: Send + 'static, R: Send + Sync + 'static> PolicyCallbacks<E, R> {
    pub(super) fn new<A, O, N>(
        storage: &EffectConstruction<R, E>,
        authorize: A,
        socket: O,
        native: N,
    ) -> Result<Self, MemoryError>
    where
        A: Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
        O: Fn(WebSocketError) -> E + Send + Sync + 'static,
        N: Fn(ServerError) -> E + Send + Sync + 'static,
    {
        fn call_authorize<E: Send + 'static, R: Send + Sync + 'static, A, O, N>(
            owner: &ErasedSharedFrame,
            storage: &EffectConstruction<R, E>,
            request: Request,
        ) -> Effect<(), E, R>
        where
            A: Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
            O: Send + Sync + 'static,
            N: Send + Sync + 'static,
        {
            owner.downcast_ref::<(A, O, N)>().map_or_else(
                || Effect::construction_refused(storage, MemoryError::UnsupportedRunContract),
                |callbacks| (callbacks.0)(request),
            )
        }
        fn call_socket<E, R, A, O, N>(
            owner: &ErasedSharedFrame,
            storage: &EffectConstruction<R, E>,
            error: WebSocketError,
        ) -> E
        where
            A: Send + Sync + 'static,
            O: Fn(WebSocketError) -> E + Send + Sync + 'static,
            N: Send + Sync + 'static,
        {
            owner.downcast_ref::<(A, O, N)>().map_or_else(
                || storage.capacity_error(MemoryError::UnsupportedRunContract),
                |callbacks| (callbacks.1)(error),
            )
        }
        fn call_native<E, R, A, O, N>(
            owner: &ErasedSharedFrame,
            storage: &EffectConstruction<R, E>,
            error: ServerError,
        ) -> E
        where
            A: Send + Sync + 'static,
            O: Send + Sync + 'static,
            N: Fn(ServerError) -> E + Send + Sync + 'static,
        {
            owner.downcast_ref::<(A, O, N)>().map_or_else(
                || storage.capacity_error(MemoryError::UnsupportedRunContract),
                |callbacks| (callbacks.2)(error),
            )
        }
        Ok(Self {
            owner: storage.capture((authorize, socket, native))?.into_erased(),
            authorize: call_authorize::<E, R, A, O, N>,
            socket: call_socket::<E, R, A, O, N>,
            native: call_native::<E, R, A, O, N>,
        })
    }
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            authorize: self.authorize,
            socket: self.socket,
            native: self.native,
        })
    }
    pub(super) fn authorize(
        &self,
        storage: &EffectConstruction<R, E>,
        request: Request,
    ) -> Effect<(), E, R> {
        (self.authorize)(&self.owner, storage, request)
    }
    pub(super) fn socket(&self, storage: &EffectConstruction<R, E>, error: WebSocketError) -> E {
        (self.socket)(&self.owner, storage, error)
    }
    pub(super) fn native(&self, storage: &EffectConstruction<R, E>, error: ServerError) -> E {
        (self.native)(&self.owner, storage, error)
    }
}
