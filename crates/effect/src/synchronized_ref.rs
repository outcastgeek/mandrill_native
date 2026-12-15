//! Effectful updates serialized through caller-selected reference storage.
use crate::internal::destruction::MetadataLock;
use crate::memory::{
    FramePool, FrameReservation, MemoryError, PreparedMemory, RegionId, SharedFrameValue,
};
use crate::{
    Effect, EffectConstruction, Exit, PreparedScopedExecution, PubSubValue, Semaphore,
    SemaphoreError, SemaphoreMemory,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// A refused reference control or mutation permit.
#[derive(Debug)]
pub enum SynchronizedRefError {
    /// Explicit physical storage could not be retained or reserved.
    Memory(MemoryError),
    /// Mutation admission refused the operation.
    Admission(SemaphoreError),
}
impl std::fmt::Display for SynchronizedRefError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(error) => error.fmt(formatter),
            Self::Admission(error) => error.fmt(formatter),
        }
    }
}
impl std::error::Error for SynchronizedRefError {}
struct Inner<A: Send + Sync + 'static> {
    current: MetadataLock<PubSubValue<A>>,
    values: FramePool<'static>,
    admission: Semaphore,
}
/// Caller-selected instance, retained-snapshot and mutation capacities.
pub struct SynchronizedRefMemory<A: Send + Sync + 'static> {
    instances: FramePool<'static>,
    values: FramePool<'static>,
    admission: SemaphoreMemory,
    value: std::marker::PhantomData<fn() -> A>,
}
impl<A: Send + Sync + 'static> SynchronizedRefMemory<A> {
    /// Checked regional storage demand for `instances` references and `versions` retained snapshots,
    /// excluding allocator headers, padding, and caller-supplied semaphore storage.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the instance or version frame pools cannot be sized.
    pub fn storage_bytes(
        instances: usize,
        versions: usize,
    ) -> Result<crate::memory::Bytes, MemoryError> {
        FramePool::storage_bytes(instances, Layout::new::<Inner<A>>())?
            .checked_add(FramePool::storage_bytes(versions, Layout::new::<A>())?)
    }
    /// Prepare control and immutable snapshot cells before sealing. `versions`
    /// includes current values and every simultaneously escaped snapshot.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot provide instance/version frames or retaining the supplied semaphore storage fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        instances: usize,
        versions: usize,
        admission: &SemaphoreMemory,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            instances: memory.frames(region, instances, Layout::new::<Inner<A>>())?,
            values: memory.frames(region, versions, Layout::new::<A>())?,
            admission: admission.try_clone()?,
            value: std::marker::PhantomData,
        })
    }
    /// Retain exactly these pools with checked ownership.
    ///
    /// # Errors
    /// Returns a memory error if retaining any instance, version or semaphore storage pool fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            instances: self.instances.try_clone()?,
            values: self.values.try_clone()?,
            admission: self.admission.try_clone()?,
            value: std::marker::PhantomData,
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if the instance/version frames or version-pool owner cannot be admitted, or an admission error if constructing the mutation semaphore fails.
    pub fn reserve(&self) -> Result<SynchronizedRefReservation<A>, SynchronizedRefError> {
        let state = self
            .instances
            .reserve()
            .map_err(SynchronizedRefError::Memory)?;
        let value = self
            .values
            .reserve()
            .map_err(SynchronizedRefError::Memory)?;
        let values = self
            .values
            .try_clone()
            .map_err(SynchronizedRefError::Memory)?;
        let admission = Semaphore::new_with_memory(1, &self.admission)
            .map_err(SynchronizedRefError::Admission)?;
        Ok(SynchronizedRefReservation {
            state,
            value,
            values,
            admission,
        })
    }
}
/// Affine instance/version/gate admission, held before constructing the value.
pub struct SynchronizedRefReservation<A: Send + Sync + 'static> {
    state: FrameReservation<'static, Inner<A>>,
    value: FrameReservation<'static, A>,
    values: FramePool<'static>,
    admission: Semaphore,
}
impl<A: Send + Sync + 'static> SynchronizedRefReservation<A> {
    /// Publish one value into the already admitted controls.
    pub fn initialize(self, value: A) -> SynchronizedRef<A> {
        SynchronizedRef {
            inner: self.state.initialize_shared(Inner {
                current: MetadataLock::new(PubSubValue::regional(self.value, value)),
                values: self.values,
                admission: self.admission,
            }),
        }
    }
}
/// Serialized updates with checked immutable snapshots and awaited permit release.
pub struct SynchronizedRef<A: Send + Sync + 'static> {
    inner: SharedFrameValue<Inner<A>>,
}
impl<A: Send + Sync + 'static> SynchronizedRef<A> {
    /// Admit all controls before publishing the initial value.
    ///
    /// # Errors
    /// Returns the reservation's memory or semaphore-admission error if the initial instance cannot be admitted.
    pub fn new(value: A, memory: &SynchronizedRefMemory<A>) -> Result<Self, SynchronizedRefError> {
        Ok(memory.reserve()?.initialize(value))
    }
    /// Retain this exact reference generation with checked ownership.
    ///
    /// # Errors
    /// Returns a memory error if retaining this shared reference generation fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
        })
    }
    /// Call the initializer only after its actual state/value/gate admission.
    pub fn make_with<E: Send + 'static, R: Send + Sync + 'static>(
        storage: &EffectConstruction<R, E>,
        memory: &SynchronizedRefMemory<A>,
        initial: impl Fn() -> A + Send + Sync + 'static,
        on_error: impl Fn(SynchronizedRefError) -> E + Send + Sync + 'static,
    ) -> Effect<Self, E, R> {
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => {
                return crate::effect_fail! {storage:storage,error:on_error(SynchronizedRefError::Memory(error)),};
            }
        };
        crate::effect_try_sync! {storage:storage,body:move||memory.reserve().map(|admitted|admitted.initialize(initial())),on_error:on_error,}
    }
    /// Read a checked immutable snapshot without waiting for an effectful writer.
    pub fn read<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<PubSubValue<A>, E, R> {
        let reference = match self.try_clone() {
            Ok(reference) => reference,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::effect_try_sync! {storage:storage,body:move||reference.inner.value().current.lock().try_clone(),on_error:storage.on_capacity,}
    }
    /// Reserve the replacement version before invoking user update work. Failure
    /// leaves the old value installed; discarded values drop outside the gate.
    pub fn modify_effect<B, E, R, F, M>(
        &self,
        storage: &EffectConstruction<R, E>,
        execution: &PreparedScopedExecution<E>,
        update: F,
        on_admission_error: M,
    ) -> Effect<B, E, R>
    where
        B: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        F: Fn(PubSubValue<A>) -> Effect<(B, A), E, R> + Send + Sync + 'static,
        M: Fn(SemaphoreError) -> E + Send + Sync + 'static,
    {
        let reference = match self.try_clone() {
            Ok(reference) => reference,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let body_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let cleanup = match execution.cleanup_config() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let mapper = match storage.recipes.reserve::<M>() {
            Ok(reservation) => reservation.initialize_shared(on_admission_error),
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let acquire_mapper = match mapper.try_clone() {
            Ok(mapper) => mapper,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let release_mapper = mapper;
        let acquire = crate::effect_map_error! {storage:storage,cleanup:cleanup,
        program:crate::effect_permit!{acquire;semaphore:&self.inner.value().admission,count:NonZeroUsize::MIN,},map:move|error|(acquire_mapper.value())(error),};
        let binding = crate::effect_resource! {binding_future;storage:storage,acquire:acquire,
        release:move|mut permit,_,_,_|std::future::ready(match permit.release_now(){Ok(_)=>Exit::Success(()),Err(error)=>Exit::Fail((release_mapper.value())(error))}),};
        crate::effect_resource! {use;storage:storage,execution:execution,binding:binding,body:move|_permit| {
            let admitted=(|| {
                let reference=reference.try_clone()?;
                let version=reference.inner.value().values.reserve::<A>()?;
                let current=reference.inner.value().current.lock().try_clone()?;
                Ok::<_,MemoryError>((reference,version,current))
            })();
            let (reference,version,current)=match admitted{Ok(admitted)=>admitted,Err(error)=>return Effect::construction_refused(&body_storage,error)};
            let update=update(current);
            let pending=MetadataLock::new(Some((reference,version,update)));
            crate::effect_future!{exit_with_context;storage:&body_storage,body:move|environment,native| {
                let pending=pending.lock().take();
                async move {
                    let Some((reference,version,update)) = pending else { return Exit::Die(crate::LibraryDefect::FutureFactoryConsumed.into()); };
                    match native.run(update,environment).await.into_failure() {
                        Ok((result,next))=>{
                            let next=PubSubValue::regional(version,next);
                            let old=std::mem::replace(&mut *reference.inner.value().current.lock(),next);
                            drop(old);
                            Exit::Success(result)
                        }
                        Err(failure)=>failure,
                    }
                }
            },}
        },}
    }
}

#[cfg(test)]
mod tests;
