//! Consuming checked companion of `ResourceValue::access`; no late observer clone.
use super::{
    Bytes, Continuation, Defect, Demand, Description, Environment, Exit, FramePool, Layout, Leaf,
    LeafAdmission, MemoryError, PhantomData, PreparedMemory, PreparedRunContext, ReadyTypes,
    RegionId, ResourceValue, Spec, Transition, leaf_dispatch, leaf_reserve, leaf_shape,
    output_origin_reserve, output_origin_shape, ready,
};
/// Retained handle providing checked access to an acquired resource value.
pub struct Access<T, F, A, E, R>
where
    T: Send + Sync + 'static,
{
    /// Owned value or retained view used by this state.
    value: ResourceValue<T>,
    /// Callback that reads or projects the retained value.
    read: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<ReadyTypes<A, E, R>>,
}
impl<T: Send + Sync + 'static> ResourceValue<T> {
    /// Simultaneously borrow two checked resource views, including aliases of
    /// one backing. No reference escapes; lexical close still invalidates views
    /// before release and a later access reports `ResourceScopeEnded`.
    pub fn with2<U: Send + Sync + 'static, A>(
        &self,
        other: &ResourceValue<U>,
        read: impl FnOnce(&T, &U) -> A,
    ) -> Result<A, Defect> {
        self.view
            .with_pair(&other.view, read)
            .map_err(|_| Defect::from(crate::LibraryDefect::ResourceScopeEnded))
    }
    /// Consuming, concrete multi-borrow graph operation. Both input views and
    /// the callback are part of the compiler-derived leaf capture layout; no
    /// observer owner is acquired after business execution begins.
    pub fn access2<U, F, A, E, R>(
        self,
        other: ResourceValue<U>,
        read: F,
    ) -> impl Description<Value = A, Error = E, Env = R>
    where
        U: Send + Sync + 'static,
        F: FnOnce(&T, &U) -> A + Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        ready(move |_: &R| match self.with2(&other, read) {
            Ok(value) => Exit::Success(value),
            Err(defect) => Exit::Die(defect),
        })
    }
    /// Acquire checked access to the retained resource value.
    pub fn access<F, A, E, R>(self, read: F) -> Access<T, F, A, E, R>
    where
        F: FnOnce(&T) -> A + Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        Access {
            value: self,
            read,
            marker: PhantomData,
        }
    }
}
impl<T, F, A, E, R> Leaf for Access<T, F, A, E, R>
where
    T: Send + Sync + 'static,
    F: FnOnce(&T) -> A + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Invoke the selected callback with its retained state.
    fn invoke(self, _environment: &R) -> Exit<A, E> {
        match self.value.with(self.read) {
            Ok(value) => Exit::Success(value),
            Err(defect) => Exit::Die(defect),
        }
    }
}
impl<T, F, A, E, R> Description for Access<T, F, A, E, R>
where
    T: Send + Sync + 'static,
    F: FnOnce(&T) -> A + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
}
impl<T, F, A, E, R> Spec for Access<T, F, A, E, R>
where
    T: Send + Sync + 'static,
    F: FnOnce(&T) -> A + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = LeafAdmission<Self, V>;
    /// Reusable provisioned backing required by this description.
    type Storage = ();
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _memory: &PreparedMemory<'static>,
        _region: RegionId,
        _capacity: usize,
        _frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<(), MemoryError> {
        let _ = cleanup;
        Ok(())
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        _capacity: usize,
        _layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        Ok(Bytes::new(0))
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = leaf_shape::<Self, V>();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let _ = (enclosing, enclosing_cleanup);
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &(),
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = leaf_reserve(frames, environment, context);
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<A, E>,
    ) -> Transition {
        Transition(leaf_dispatch(self, admission, finish.0))
    }
}
