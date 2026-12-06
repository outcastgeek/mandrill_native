//! Client transform callbacks retained in the caller's construction frames.
use crate::memory::{ErasedSharedFrame, MemoryError};
use crate::{Effect, EffectConstruction};

type Invoke<I, O, E, R> = fn(&ErasedSharedFrame, I, fn(MemoryError) -> E) -> Effect<O, E, R>;
/// Selected client middleware callback retained with its native invocation state.
pub struct ClientCallback<I, O, E, R>
where
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    owner: ErasedSharedFrame,
    invoke: Invoke<I, O, E, R>,
    on_capacity: fn(MemoryError) -> E,
}
impl<I, O, E, R> ClientCallback<I, O, E, R>
where
    I: Send + 'static,
    O: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    pub(super) fn new<F>(
        storage: &EffectConstruction<R, E>,
        callback: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(I) -> Effect<O, E, R> + Send + Sync + 'static,
    {
        fn invoke<I, O, E, R, F>(
            owner: &ErasedSharedFrame,
            input: I,
            on_capacity: fn(MemoryError) -> E,
        ) -> Effect<O, E, R>
        where
            I: Send + 'static,
            O: Send + 'static,
            E: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn(I) -> Effect<O, E, R> + Send + Sync + 'static,
        {
            owner.downcast_ref::<F>().map_or_else(
                || Effect::capacity_refused(MemoryError::UnsupportedRunContract, on_capacity),
                |callback| callback(input),
            )
        }
        Ok(Self {
            owner: storage.capture(callback)?.into_erased(),
            invoke: invoke::<I, O, E, R, F>,
            on_capacity: storage.on_capacity,
        })
    }
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
            on_capacity: self.on_capacity,
        })
    }
    pub(crate) fn call(&self, input: I) -> Effect<O, E, R> {
        (self.invoke)(&self.owner, input, self.on_capacity)
    }
}
