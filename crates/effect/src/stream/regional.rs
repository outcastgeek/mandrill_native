//! Caller-backed descriptions over the normal Stream opener/reader protocol.
use super::{Arc, Chunk, Effect, Exit, Open, Scope, Stream, StreamReader};
use crate::memory::{ErasedSharedFrame, MemoryError};
use crate::{EffectConstruction, PreparedCleanupConfig, ResourceBinding, ResourceValue};
use std::marker::PhantomData;

/// Opens a typed stream reader from an erased regional recipe owner.
type OpenInvocation<A, E, R> =
    fn(&ErasedSharedFrame, Scope<E>, fn(MemoryError) -> E) -> Effect<StreamReader<A, E, R>, E, R>;

/// Shareable stream opener that keeps its callback in selected recipe storage.
pub(super) struct StoredOpen<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Regional owner of the opener's erased concrete recipe.
    owner: ErasedSharedFrame,
    /// Typed dispatch function paired with the recipe owner.
    invoke: OpenInvocation<A, E, R>,
    /// Maps a memory refusal into the stream's typed error.
    pub(super) on_capacity: fn(MemoryError) -> E,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StoredOpen<A, E, R> {
    /// Retains the opener through a checked share of its recipe owner.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
            on_capacity: self.on_capacity,
        })
    }
    /// Calls the stored opener using the scope selected for this read.
    pub(super) fn open(&self, scope: Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> {
        (self.invoke)(&self.owner, scope, self.on_capacity)
    }
}
/// Regional recipe for opening a resource-backed stream reader.
struct PullOpen<T, Pull, A, E, R>
where
    T: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Scoped acquisition and release recipe for the reader's resource.
    binding: ResourceBinding<T, E, R>,
    /// Converts the acquired resource handle into its pull effect.
    pull: Pull,
    /// Construction storage selected when the stream was built.
    storage: EffectConstruction<R, E>,
    /// Prepared storage for the resource's pending cleanup.
    cleanup: PreparedCleanupConfig<E>,
    /// Links the recipe to its item type without storing an item.
    item: PhantomData<fn() -> A>,
}
/// Shares the recipe and binding, acquires in the supplied scope, and constructs the pull effect.
fn open<T, Pull, A, E, R>(
    owner: &ErasedSharedFrame,
    scope: Scope<E>,
    _: fn(MemoryError) -> E,
) -> Effect<StreamReader<A, E, R>, E, R>
where
    T: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    Pull: Fn(ResourceValue<T>) -> Effect<Chunk<A>, E, R> + Send + Sync + 'static,
{
    // SAFETY: from_pull_future initializes this exact record and dispatcher pair.
    let recipe = unsafe { owner.typed_ref_unchecked::<PullOpen<T, Pull, A, E, R>>() };
    let admitted = (|| Ok::<_, MemoryError>((owner.try_clone()?, recipe.binding.try_clone()?)))();
    let (pull, binding) = match admitted {
        Ok(admitted) => admitted,
        Err(error) => return Effect::construction_refused(&recipe.storage, error),
    };
    let opened = binding.acquire_scoped_with_storage(&recipe.storage, &recipe.cleanup, scope);
    crate::effect_map! {storage:&recipe.storage,program:opened,map:move|resource| {
        // SAFETY: the checked alias retains the same exact callback record.
        let recipe=unsafe{pull.typed_ref_unchecked::<PullOpen<T,Pull,A,E,R>>()};
        StreamReader::new((recipe.pull)(resource))
    },}
}
/// Stores acquisition, pull, and asynchronous release in selected regional storage.
pub(super) fn from_pull_future<T, Pull, A, E, R, F, P>(
    storage: &EffectConstruction<R, E>,
    cleanup: &PreparedCleanupConfig<E>,
    acquire: Effect<T, E, R>,
    pull: Pull,
    release: F,
) -> Stream<A, E, R>
where
    T: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    Pull: Fn(ResourceValue<T>) -> Effect<Chunk<A>, E, R> + Send + Sync + 'static,
    F: for<'a> Fn(T, crate::PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: std::future::Future<Output = Exit<(), E>> + Send + 'static,
{
    let admitted = (|| {
        let slot = storage.recipes.reserve::<PullOpen<T, Pull, A, E, R>>()?;
        let selected = storage.try_clone()?;
        let cleanup = cleanup.try_clone()?;
        let binding = crate::effect_resource! {binding_future;storage:storage,acquire:acquire,release:release,};
        Ok::<_, MemoryError>(
            slot.initialize_shared(PullOpen {
                binding,
                pull,
                storage: selected,
                cleanup,
                item: PhantomData,
            })
            .into_erased(),
        )
    })();
    match admitted {
        Ok(owner) => Stream {
            open: Open::Regional(StoredOpen {
                owner,
                invoke: open::<T, Pull, A, E, R>,
                on_capacity: storage.on_capacity,
            }),
        },
        Err(error) => Stream {
            open: Open::Refused(error, storage.on_capacity),
        },
    }
}

/// Store one normal opener callback in the actual selected recipe authority.
pub(super) fn from_open<A, E, R, F>(
    storage: &EffectConstruction<R, E>,
    callback: F,
) -> Stream<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> + Send + Sync + 'static,
{
    /// Recovers the typed open callback or reports an invalid recipe layout.
    fn invoke<A, E, R, F>(
        owner: &ErasedSharedFrame,
        scope: Scope<E>,
        on_capacity: fn(MemoryError) -> E,
    ) -> Effect<StreamReader<A, E, R>, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        F: Fn(Scope<E>) -> Effect<StreamReader<A, E, R>, E, R> + Send + Sync + 'static,
    {
        owner.downcast_ref::<F>().map_or_else(
            || Effect::capacity_refused(MemoryError::InvalidLayout, on_capacity),
            |callback| callback(scope),
        )
    }
    match storage.capture(callback) {
        Ok(owner) => Stream {
            open: Open::Regional(StoredOpen {
                owner: owner.into_erased(),
                invoke: invoke::<A, E, R, F>,
                on_capacity: storage.on_capacity,
            }),
        },
        Err(error) => Stream::capacity_refused(error, storage.on_capacity),
    }
}
