//! Serialized complete refresh and request-local immutable catalogue selection.

use super::catalog::{CultureMetadata, PreparedCatalogData};
use super::{
    BoundMessage, Catalog, CatalogDefinition, CatalogLimits, CatalogResource, CultureId,
    CultureSet, LocalizationError, MessageContract, MissingMessage,
};
use crate::{effect_future, effect_map, effect_ref};
use effect::memory::{
    Buffer, Bytes, FramePool, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease,
    SlotPool,
};
use effect::{
    Effect, EffectConstruction, Exit, HasClock, HasTaskSpawner, PreparedScopedExecution, Scope,
    SemaphoreMemory, SynchronizedRef, SynchronizedRefError, SynchronizedRefMemory, effect,
};
use effect_server::Request;
use std::collections::BTreeMap;
use std::marker::PhantomData;
use std::mem::{ManuallyDrop, MaybeUninit};
use std::num::NonZeroUsize;
use std::ops::Deref;
use std::sync::Arc;
use std::time::Duration;

/// Native culture selection result, installed before application request projection.
#[derive(Clone)]
#[must_use]
pub struct CatalogSelection {
    /// UI message lookup culture.
    pub ui: CultureId,
    /// Separate selected culture supplied to typed argument formatters.
    pub formatting: CultureId,
    /// Headers which influenced language selection, used for response variation.
    pub vary: Arc<[http::HeaderName]>,
}
/// Protected reload status. Failure values contain category/identity, not source
/// documents, provider exception strings or user message arguments.
#[derive(Clone)]
#[must_use]
pub struct CatalogStatus {
    /// Logical successful content generation; unchanged resources retain this value.
    pub generation: u64,
    /// Last refresh's safe expected failure category, if one occurred.
    pub failure: Option<LocalizationError>,
}

/// Region-owned generation records retained by the runtime and every pinned reader.
#[must_use]
pub struct PreparedCatalogGenerations<C: Send + Sync + 'static> {
    /// Reusable initialized-generation owner slots.
    slots: SlotPool<'static, MaybeUninit<Catalog<C>>>,
    /// Prepared bounded source, pre-parsed template parts, and JSON reader storage for each retained generation.
    data: SlotPool<'static, PreparedCatalogData>,
    /// Prepared per-resource file scratch buffers.
    files: SlotPool<'static, Buffer<'static>>,
    /// Selected maximum resource count used to size generation backing.
    resources: NonZeroUsize,
}
impl<C: Send + Sync + 'static> PreparedCatalogGenerations<C> {
    /// Size actual generation records, template bytes/parts/index, JSON reader scratch, and bounded file-read scratch.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if catalogue generation, entry, template, or source backing cannot be represented.
    pub fn storage_bytes(
        generations: NonZeroUsize,
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        let source = Bytes::new(limits.bytes.get());
        SlotPool::<MaybeUninit<Catalog<C>>>::storage_bytes(generations.get())?
            .checked_add(SlotPool::<PreparedCatalogData>::storage_bytes(
                generations.get(),
            )?)?
            .checked_add(SlotPool::<Buffer<'static>>::storage_bytes(
                generations.get(),
            )?)?
            .checked_add(
                PreparedCatalogData::storage_bytes(limits, resources)?
                    .checked_add(source)?
                    .checked_mul(generations.get())?,
            )
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including `RegionAllocator` headers and alignment padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if catalogue generation, entry, template, or source backing cannot be represented.
    pub fn partition_demand(
        generations: NonZeroUsize,
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        crate::slot_pool_partition_demand::<MaybeUninit<Catalog<C>>>(generations.get())?
            .checked_add(crate::slot_pool_partition_demand::<PreparedCatalogData>(
                generations.get(),
            )?)?
            .checked_add(crate::buffer_pool_partition_demand(
                generations.get(),
                Bytes::new(limits.bytes.get()),
            )?)?
            .checked_add(
                PreparedCatalogData::partition_demand(limits, resources)?
                    .checked_mul(generations.get())?,
            )
    }

    /// Provision the fixed number of simultaneously live generation owners.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional allocation refusal while preparing catalogue generations.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        generations: NonZeroUsize,
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let source = Bytes::new(limits.bytes.get());
        Ok(Self {
            slots: memory.slots(region, generations.get(), |_| Ok(MaybeUninit::uninit()))?,
            data: memory.slots(region, generations.get(), |_| {
                PreparedCatalogData::prepare(memory, region, limits, resources)
            })?,
            files: memory.buffers(region, generations.get(), source)?,
            resources,
        })
    }

    /// Retain the exact startup-selected generation and resource-buffer pools.
    ///
    /// # Errors
    /// Returns the actual memory refusal if generation or file-buffer pool ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: self.slots.try_clone()?,
            data: self.data.try_clone()?,
            files: self.files.try_clone()?,
            resources: self.resources,
        })
    }

    /// Build a file resource whose bytes are read into the selected prepared scratch pool.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the prepared file-buffer pool handle cannot be retained.
    pub fn file<R: effect::HasBlockingExecutor + Send + Sync + 'static>(
        &self,
        identity: impl Into<Arc<str>>,
        culture: CultureId,
        path: std::path::PathBuf,
        maximum: NonZeroUsize,
    ) -> Result<CatalogResource<R>, MemoryError> {
        Ok(CatalogResource::prepared_file(
            identity,
            culture,
            path,
            maximum,
            self.files.try_clone()?,
        ))
    }
}

/// Shared regional storage initialized with exactly one immutable catalog generation.
type GenerationSlot<C> = SharedSlot<'static, MaybeUninit<Catalog<C>>>;
/// Counted initialized catalog slot whose final owner destroys the catalog before returning backing.
struct PreparedGeneration<C: Send + Sync + 'static>(ManuallyDrop<GenerationSlot<C>>);
impl<C: Send + Sync + 'static> PreparedGeneration<C> {
    /// Initialize a uniquely leased catalog slot before publishing shared generation ownership.
    fn new(mut slot: SlotLease<'static, MaybeUninit<Catalog<C>>>, catalog: Catalog<C>) -> Self {
        *slot = MaybeUninit::new(catalog);
        Self(ManuallyDrop::new(slot.share()))
    }

    /// Retain the same immutable generation, propagating regional ownership refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.0.try_clone()?)))
    }
}
impl<C: Send + Sync + 'static> Drop for PreparedGeneration<C> {
    /// On the final owner, destroy the initialized catalog before returning its physical slot, including on destructor unwind.
    fn drop(&mut self) {
        // SAFETY: this destructor takes the mandatory owner exactly once.
        let slot = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = slot.into_last() {
            // SAFETY: publication initialized this slot before sharing; the last
            // owner alone consumes its catalogue.
            let catalog = unsafe { slot.assume_init_read() };
            let mut cleanup = effect::__private::CleanupUnwinds::new();
            cleanup.capture(|| drop(catalog));
            cleanup.capture(|| drop(slot));
            cleanup.finish();
        }
    }
}
impl<C: Send + Sync + 'static> Deref for PreparedGeneration<C> {
    /// The immutable catalog family retained by this generation owner.
    type Target = Catalog<C>;
    /// Borrow the initialized immutable catalog while this owner prevents slot retirement.
    fn deref(&self) -> &Self::Target {
        // SAFETY: new initializes uniquely before sharing; try_clone retains
        // only an existing initialized owner,
        // and the catalogue remains initialized until the last owner retires.
        unsafe { self.0.assume_init_ref() }
    }
}
/// Ordinary or prepared ownership of a complete immutable catalog generation.
enum Generation<C: Send + Sync + 'static> {
    Ordinary(Arc<Catalog<C>>),
    Prepared(PreparedGeneration<C>),
}
impl<C: Send + Sync + 'static> Generation<C> {
    /// Retain the same immutable generation, propagating regional ownership refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(catalog) => Self::Ordinary(catalog.clone()),
            Self::Prepared(slot) => Self::Prepared(slot.try_clone()?),
        })
    }
}
impl<C: Send + Sync + 'static> Deref for Generation<C> {
    /// The immutable catalog family retained by this generation owner.
    type Target = Catalog<C>;
    /// Borrow the initialized immutable catalog while this owner prevents slot retirement.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(catalog) => catalog,
            Self::Prepared(slot) => slot,
        }
    }
}

/// Atomic generation and status snapshot; readers always retain the same owner.
struct State<C: Send + Sync + 'static> {
    /// Complete prepared catalogue, shared without cloning templates.
    catalog: Generation<C>,
    /// Safe protected refresh outcome.
    status: CatalogStatus,
}

/// Selected request-to-culture Effect factory executed before environment projection.
type SelectCulture<R> =
    dyn Fn(Request) -> Effect<Arc<CatalogSelection>, LocalizationError, R> + Send + Sync;

/// Caller-provisioned synchronized catalogue state and runtime operation storage.
#[must_use]
pub struct LocalizationRuntimeMemory<C: Send + Sync + 'static> {
    /// Prepared synchronized catalog/status state capacity.
    states: SynchronizedRefMemory<State<C>>,
    /// Prepared construction frames for catalog runtime recipes.
    recipes: FramePool<'static>,
    /// Selected scope execution authority for catalog acquisition and refresh.
    execution: PreparedScopedExecution<LocalizationError>,
}
impl<C: Send + Sync + 'static> LocalizationRuntimeMemory<C> {
    /// Checked regional payload demand for `instances` runtimes and `versions` retained snapshots,
    /// excluding allocator headers, padding, and caller-supplied gate, recipe, and execution pools.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the synchronized reference pools cannot be sized.
    pub fn storage_bytes(instances: usize, versions: usize) -> Result<Bytes, MemoryError> {
        SynchronizedRefMemory::<State<C>>::storage_bytes(instances, versions)
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including `RegionAllocator` headers and
    /// alignment padding, excluding caller-supplied gate, recipe, and execution pools.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the synchronized reference pools cannot be sized.
    pub fn partition_demand(
        instances: usize,
        versions: usize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let one_instance_total = SynchronizedRefMemory::<State<C>>::storage_bytes(1, 0)?.get();
        let zero_version_cells =
            FramePool::storage_bytes(0, std::alloc::Layout::new::<State<C>>())?.get();
        let one_instance_cells =
            FramePool::storage_bytes(1, std::alloc::Layout::new::<()>())?.get();
        let inner_size = one_instance_total
            .checked_sub(zero_version_cells)
            .and_then(|value| value.checked_sub(one_instance_cells))
            .ok_or(MemoryError::InvalidLayout)?;
        let inner_align =
            std::mem::align_of::<effect::memory::MetadataLock<effect::PubSubValue<State<C>>>>()
                .max(std::mem::align_of::<FramePool<'static>>())
                .max(std::mem::align_of::<effect::Semaphore>());
        let inner_layout = std::alloc::Layout::from_size_align(inner_size, inner_align)
            .map_err(|_| MemoryError::InvalidLayout)?;
        crate::frame_pool_partition_demand(instances, inner_layout)?.checked_add(
            crate::frame_pool_partition_demand(versions, std::alloc::Layout::new::<State<C>>())?,
        )
    }

    /// Prepare exactly the requested concurrent runtimes and retained state
    /// versions. The supplied gate, recipes and cleanup retain caller capacity.
    ///
    /// # Errors
    /// Returns the actual regional state, recipe, callback, cleanup, or ownership refusal while preparing runtimes.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        instances: usize,
        versions: usize,
        gates: &SemaphoreMemory,
        recipes: &FramePool<'static>,
        execution: &PreparedScopedExecution<LocalizationError>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            states: SynchronizedRefMemory::prepare(memory, region, instances, versions, gates)?,
            recipes: recipes.try_clone()?,
            execution: execution.try_clone()?,
        })
    }
    /// Retain the exact startup-selected physical authorities.
    ///
    /// # Errors
    /// Returns the actual memory refusal if runtime state or selected storage ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            states: self.states.try_clone()?,
            recipes: self.recipes.try_clone()?,
            execution: self.execution.try_clone()?,
        })
    }
    /// Build construction authority from the selected prepared recipe frames and memory error mapper.
    fn construction<R: Send + Sync + 'static>(
        &self,
    ) -> Result<EffectConstruction<R, LocalizationError>, MemoryError> {
        effect! {construction;pool:&self.recipes,on_capacity:LocalizationError::Memory,}
    }
}
/// Keep synchronized-reference backing refusal distinct from reference admission refusal.
const fn reference_error(error: &SynchronizedRefError) -> LocalizationError {
    match error {
        SynchronizedRefError::Memory(error) => LocalizationError::Memory(*error),
        SynchronizedRefError::Admission(_) => LocalizationError::Admission,
    }
}

/// Inert catalogue policy; runtime state uses explicit caller storage.
pub struct Localization<C: Send + Sync + 'static, R: Send + Sync + 'static> {
    /// Prepared family/resources/argument contracts.
    pub(crate) catalogue: CatalogDefinition<C, R>,
    /// Explicit culture/parent/default precedence.
    pub(crate) cultures: CultureSet,
    /// Native selection callback before the request environment is projected.
    pub(crate) select_by: Arc<SelectCulture<R>>,
    /// Deliberately selected absent-message behavior.
    pub(crate) missing: MissingMessage,
    /// Positive elapsed refresh interval; None means explicit/manual refresh only.
    pub(crate) reload: Option<Duration>,
    /// Optional prepared generation pools selected before runtime acquisition.
    generations: Option<PreparedCatalogGenerations<C>>,
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> Localization<C, R> {
    /// Retain the same inert metadata, callbacks, and optional prepared generation pools.
    ///
    /// # Errors
    /// Returns the actual memory refusal if prepared generation pool ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            catalogue: self.catalogue.clone(),
            cultures: self.cultures.clone(),
            select_by: self.select_by.clone(),
            missing: self.missing,
            reload: self.reload,
            generations: self
                .generations
                .as_ref()
                .map(PreparedCatalogGenerations::try_clone)
                .transpose()?,
        })
    }
    /// Validate positive refresh duration and retain the typed selected callbacks.
    ///
    /// # Errors
    /// Returns a definition error for a zero reload interval or resource cultures outside the selected set.
    pub fn new(
        catalogue: CatalogDefinition<C, R>,
        cultures: CultureSet,
        select_by: impl Fn(Request) -> Effect<CatalogSelection, LocalizationError, R>
        + Send
        + Sync
        + 'static,
        missing: MissingMessage,
        reload: Option<Duration>,
    ) -> Result<Self, LocalizationError> {
        Self::with_selection(
            catalogue,
            cultures,
            move |request| {
                effect_map! { program: select_by(request), map: Arc::new, }
            },
            missing,
            reload,
        )
    }

    /// Select shared language choices and admit a physical generation before loading sources.
    ///
    /// # Errors
    /// Returns a definition error for a zero reload interval or resource cultures outside the selected set.
    pub fn new_prepared(
        catalogue: CatalogDefinition<C, R>,
        cultures: CultureSet,
        select_by: impl Fn(Request) -> Effect<Arc<CatalogSelection>, LocalizationError, R>
        + Send
        + Sync
        + 'static,
        missing: MissingMessage,
        reload: Option<Duration>,
        generations: PreparedCatalogGenerations<C>,
    ) -> Result<Self, LocalizationError> {
        Ok(
            Self::with_selection(catalogue, cultures, select_by, missing, reload)?
                .with_prepared_generations(generations),
        )
    }

    /// Validate culture resources and reload timing before retaining the selected request culture callback.
    fn with_selection(
        catalogue: CatalogDefinition<C, R>,
        cultures: CultureSet,
        select_by: impl Fn(Request) -> Effect<Arc<CatalogSelection>, LocalizationError, R>
        + Send
        + Sync
        + 'static,
        missing: MissingMessage,
        reload: Option<Duration>,
    ) -> Result<Self, LocalizationError> {
        if reload.is_some_and(|duration| duration.is_zero()) {
            return Err(LocalizationError::Definition("reload interval".into()));
        }
        catalogue.validate_cultures(&cultures)?;
        Ok(Self {
            catalogue,
            cultures,
            select_by: Arc::new(select_by),
            missing,
            reload,
            generations: None,
        })
    }

    /// Use the prepared partition for current, refreshing and request-pinned generations.
    #[must_use]
    pub fn with_prepared_generations(mut self, generations: PreparedCatalogGenerations<C>) -> Self {
        self.generations = Some(generations);
        self
    }

    /// Load one complete replacement generation using the configured ordinary or prepared storage path,
    /// framing the loader effect in `storage`.
    fn load_generation(
        &self,
        storage: &EffectConstruction<R, LocalizationError>,
    ) -> Effect<Generation<C>, LocalizationError, R> {
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let load_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<R>, context| {
                let definition = definition.try_clone();
                let load_storage = load_storage.try_clone();
                async move {
                    let definition = match definition {
                        Ok(definition) => definition,
                        Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
                    };
                    let load_storage = match load_storage {
                        Ok(storage) => storage,
                        Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
                    };
                    let slot = match &definition.generations {
                        Some(generations)
                            if definition.catalogue.resource_count()
                                > generations.resources.get() =>
                        {
                            return Exit::Fail(LocalizationError::Limit(
                                "catalogue resources".into(),
                            ));
                        }
                        Some(generations) => match generations.slots.checkout() {
                            Ok(slot) => Some(slot),
                            Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
                        },
                        None => None,
                    };
                    let data = match definition
                        .generations
                        .as_ref()
                        .map(|generations| generations.data.try_clone())
                        .transpose()
                    {
                        Ok(data) => data,
                        Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
                    };
                    let catalog = match effect::effect! {
                        run_in_context;
                        context: context,
                        program: definition.catalogue.load_with(Some(&load_storage), data),
                        environment: env,
                    }
                    .await
                    .into_failure()
                    {
                        Ok(catalog) => catalog,
                        Err(failure) => return failure,
                    };
                    Exit::Success(match slot {
                        Some(slot) => Generation::Prepared(PreparedGeneration::new(slot, catalog)),
                        None => Generation::Ordinary(Arc::new(catalog)),
                    })
                }
            },
        }
    }
    /// Acquire one validated generation before serving, then optionally fork one
    /// serialized refresh worker into the supplied host scope. Partial startup is
    /// owned immediately; refresh/provider cleanup remains in the caller's E channel.
    pub fn scoped<E, F>(
        &self,
        scope: Scope<E>,
        inject: F,
        memory: &LocalizationRuntimeMemory<C>,
        startup: &EffectConstruction<R, E>,
    ) -> Effect<CatalogRuntime<C, R>, E, R>
    where
        E: Send + 'static,
        F: Fn(LocalizationError) -> E + Send + Sync + 'static,
        R: HasClock + HasTaskSpawner,
    {
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(startup, error),
        };
        let memory = match memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => return Effect::construction_refused(startup, error),
        };
        let inject = match memory.recipes.reserve::<F>() {
            Ok(frame) => frame.initialize_shared(inject),
            Err(error) => return Effect::construction_refused(startup, error),
        };
        let selected = match startup.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(startup, error),
        };
        effect_future! {exit_with_context;storage:startup,body:move|environment:Arc<R>,native| {
            let scope=scope.try_clone().map_err(|error|selected.capacity_error(error));
            let admitted=(||Ok::<_,MemoryError>((definition.try_clone()?,memory.try_clone()?,inject.try_clone()?,selected.try_clone()?)))().map_err(|error|selected.capacity_error(error));
            async move {
                let scope=match scope {Ok(scope)=>scope,Err(error)=>return Exit::Fail(error)};
                let (definition,memory,inject,storage)=match admitted {Ok(admitted)=>admitted,Err(error)=>return Exit::Fail(error)};
                // State, initial snapshot and mutation authority precede loader
                // side effects; a refusal cannot launch an unowned runtime.
                let state=match memory.states.reserve(){Ok(state)=>state,Err(error)=>return Exit::Fail((inject.value())(reference_error(&error)))};
                let load_storage=match memory.construction::<R>(){Ok(storage)=>storage,Err(error)=>return Exit::Fail((inject.value())(LocalizationError::Memory(error)))};
                let catalog=match native.run(definition.load_generation(&load_storage),Arc::clone(&environment)).await.into_failure::<CatalogRuntime<C,R>>() {
                    Ok(catalog)=>catalog,Err(failure)=>return failure.map_error(|error|(inject.value())(error)),
                };
                let interval=definition.reload;
                let runtime=CatalogRuntime{definition,state:state.initialize(State{catalog,status:CatalogStatus{generation:0,failure:None}}),memory};
                let Some(interval)=interval else {return Exit::Success(runtime)};
                let worker_runtime=match runtime.try_clone(){Ok(runtime)=>runtime,Err(error)=>return Exit::Fail(storage.capacity_error(error))};
                let worker_inject=match inject.try_clone(){Ok(inject)=>inject,Err(error)=>return Exit::Fail(storage.capacity_error(error))};
                let worker_storage=match storage.try_clone(){Ok(storage)=>storage,Err(error)=>return Exit::Fail(storage.capacity_error(error))};
                let worker=effect_future!{exit_with_context;storage:&storage,body:move|environment:Arc<R>,native| {
                    let admitted=(||Ok::<_,MemoryError>((worker_runtime.try_clone()?,worker_inject.try_clone()?,worker_storage.try_clone()?)))().map_err(|error|worker_storage.capacity_error(error));
                    async move {
                        let (runtime,inject,storage)=match admitted {Ok(admitted)=>admitted,Err(error)=>return Exit::Fail(error)};
                        loop {
                            match native.run(effect!{sleep;storage:&storage,duration:interval,},Arc::clone(&environment)).await.into_failure::<()>() {
                                Ok(())=>(),Err(failure)=>return failure,
                            }
                            match native.run(runtime.reload(),Arc::clone(&environment)).await {
                                Exit::Success(())|Exit::Fail(_)=>(),Exit::Die(defect)=>return Exit::Die(defect),Exit::Interrupted=>return Exit::Interrupted,
                                Exit::FinalizationFailed(failure)=>return Exit::<(),LocalizationError>::FinalizationFailed(failure).map_error(|error|(inject.value())(error)),
                            }
                        }
                    }
                },};
                match native.run(effect::effect_scope!{fork;scope:scope,program:worker,},environment).await.into_failure::<CatalogRuntime<C,R>>() {
                    Ok(_)=>Exit::Success(runtime),Err(failure)=>failure,
                }
            }
        },}
    }
}
/// Host-owned catalogue runtime. The core synchronized reference serializes
/// refreshes; current readers do not block on I/O and cannot see partial contents.
#[must_use]
pub struct CatalogRuntime<C: Send + Sync + 'static, R: Send + Sync + 'static> {
    /// Original typed policy/source/culture callbacks.
    definition: Localization<C, R>,
    /// Atomic complete generation and last refresh status.
    state: SynchronizedRef<State<C>>,
    /// Retained construction, state and scope backing for this localization runtime.
    memory: LocalizationRuntimeMemory<C>,
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> CatalogRuntime<C, R> {
    /// Share one refresh/generation owner rather than starting another worker.
    ///
    /// # Errors
    /// Returns the actual memory refusal if pinned generation, state, or runtime storage cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            definition: self.definition.try_clone()?,
            state: self.state.try_clone()?,
            memory: self.memory.try_clone()?,
        })
    }
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> CatalogRuntime<C, R> {
    /// Serialize a complete load before atomic replacement. Expected failures
    /// update protected status while retaining last good content/generation.
    /// Defect/interruption/cleanup remain their original Effect outcomes.
    pub fn reload(&self) -> Effect<(), LocalizationError, R> {
        let storage = match self.memory.construction() {
            Ok(storage) => storage,
            Err(error) => {
                return effect::effect_fail! {pool:&self.memory.recipes,error:error,on_capacity:LocalizationError::Memory,};
            }
        };
        let updates = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let source = match self.definition.try_clone() {
            Ok(source) => source,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let modified = effect_ref! {synchronized;reference:self.state,storage:&storage,execution:&self.memory.execution,
            modify:move|old:effect::PubSubValue<State<C>>| {
                let load=source.load_generation(&updates);
                effect_future!{exit_with_context;storage:&updates,body:move|environment,native| {
                    let admitted=(||Ok::<_,MemoryError>((old.try_clone()?,load.try_clone_recipe()?)))().map_err(LocalizationError::Memory);
                    async move {
                        let (old,load)=match admitted{Ok(admitted)=>admitted,Err(error)=>return Exit::Fail(error)};
                        let outcome=native.run(load,environment).await;
                        match reloaded(&old,outcome) {
                            Ok(next)=>Exit::Success(next),
                            Err(error)=>Exit::Fail(error),
                        }
                    }
                },}
            },on_error:|_|LocalizationError::Admission,
        };
        effect_future! {exit_with_context;storage:&storage,body:move|environment,native| {
            let modified=modified.try_clone_recipe().map_err(LocalizationError::Memory);
            async move {match modified {
                Ok(modified)=>match native.run(modified,environment).await.into_failure::<()>(){Ok(outcome)=>outcome,Err(failure)=>failure},
                Err(error)=>Exit::Fail(error),
            }}
        },}
    }
    /// Read protected refresh status without exposing or cloning source/catalogue payloads.
    pub fn status(&self) -> Effect<CatalogStatus, LocalizationError, R> {
        let storage = match self.memory.construction() {
            Ok(storage) => storage,
            Err(error) => {
                return effect::effect_fail! {pool:&self.memory.recipes,error:error,on_capacity:LocalizationError::Memory,};
            }
        };
        effect_map! {storage:&storage,program:effect_ref!{synchronized_read;reference:self.state,storage:&storage,},map:|state|state.status.clone(),}
    }
    /// Select native cultures and pin one exact immutable generation before the
    /// application's request environment projection. The extension stores a handle,
    /// never request-scoped services inside the reload worker.
    pub fn for_request(&self, request: Request) -> Effect<PinnedCatalog<C>, LocalizationError, R> {
        let storage = match self.memory.construction() {
            Ok(storage) => storage,
            Err(error) => {
                return effect::effect_fail! {
                    pool: &self.memory.recipes,
                    error: error,
                    on_capacity: LocalizationError::Memory,
                };
            }
        };
        let read_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let state = match self.state.try_clone() {
            Ok(state) => state,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let cultures = self.definition.cultures.clone();
        let missing = self.definition.missing;
        let selected = (self.definition.select_by)(request);
        effect! {
            bind;
            storage: &storage,
            program: selected,
            body: move |selection| {
                let cultures = cultures.clone();
                let result_storage = match read_storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => return Effect::construction_refused(&read_storage, error),
                };
                let read = effect_ref! {
                    synchronized_read;
                    reference: state,
                    storage: &read_storage,
                };
                effect! {
                    bind;
                    storage: &read_storage,
                    program: read,
                    body: move |snapshot| {
                        let pinned = pin_catalog(&cultures, selection.clone(), &snapshot, missing);
                        effect::effect_from_result! {
                            once;
                            storage: &result_storage,
                            result: pinned,
                        }
                    },
                }
            },
        }
    }
}

/// Validate the selected UI and formatting cultures in a single metadata lookup and pin the snapshot generation.
fn pin_catalog<C: Send + Sync + 'static>(
    cultures: &CultureSet,
    selection: Arc<CatalogSelection>,
    state: &State<C>,
    missing: MissingMessage,
) -> Result<PinnedCatalog<C>, LocalizationError> {
    let culture = cultures
        .metadata(&selection.ui)
        .map_err(|_| LocalizationError::Definition("selected cultures".into()))?;
    if selection.formatting != selection.ui && !cultures.contains(&selection.formatting) {
        return Err(LocalizationError::Definition("selected cultures".into()));
    }
    let catalog = state
        .catalog
        .try_clone()
        .map_err(LocalizationError::Memory)?;
    Ok(PinnedCatalog {
        catalog: Ok(catalog),
        generation: state.status.generation,
        selection,
        culture,
        missing,
        marker: PhantomData,
    })
}
/// Request-local exact generation and language selection. Clone shares immutable
/// catalogue ownership and cannot silently reload midway through rendering.
#[must_use]
pub struct PinnedCatalog<C: Send + Sync + 'static> {
    /// Complete immutable generation retained until request/body cleanup ends,
    /// or the regional owner-limit refusal recorded if an infallible `Clone` could not retain it.
    catalog: Result<Generation<C>, MemoryError>,
    /// Content generation selected for this request.
    pub generation: u64,
    /// UI/formatting/vary metadata selected before request projection.
    pub selection: Arc<CatalogSelection>,
    /// Prepared exact/parent/default lookup order.
    culture: CultureMetadata,
    /// Explicit selected missing policy.
    missing: MissingMessage,
    /// Compile-time catalogue marker, without a runtime instance.
    marker: PhantomData<fn() -> C>,
}
impl<C: Send + Sync + 'static> Clone for PinnedCatalog<C> {
    /// Share one generation without copying catalogue/application payloads;
    /// any regional owner-limit refusal is preserved as a typed memory error without panicking.
    fn clone(&self) -> Self {
        let catalog = match &self.catalog {
            Ok(generation) => generation.try_clone(),
            Err(error) => Err(*error),
        };
        Self {
            catalog,
            generation: self.generation,
            selection: self.selection.clone(),
            culture: self.culture.clone(),
            missing: self.missing,
            marker: PhantomData,
        }
    }
}
impl<C: Send + Sync + 'static> PinnedCatalog<C> {
    /// Share one immutable generation owner while immediately reporting regional owner-limit refusals.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the pinned generation cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let catalog = match &self.catalog {
            Ok(generation) => generation.try_clone()?,
            Err(error) => return Err(*error),
        };
        Ok(Self {
            catalog: Ok(catalog),
            generation: self.generation,
            selection: self.selection.clone(),
            culture: self.culture.clone(),
            missing: self.missing,
            marker: PhantomData,
        })
    }
    /// Format only a message from this catalogue family, with its typed argument
    /// contract. Exact/parent/default precedence matches enumeration/native access.
    ///
    /// # Errors
    /// Returns catalogue-identity, missing-message, argument-formatting, or rendered-byte-limit failures.
    pub fn text<M: MessageContract<Catalogue = C>>(
        &self,
        message: &BoundMessage<M>,
    ) -> Result<String, LocalizationError> {
        let mut output = String::new();
        self.write_text(message, |text| {
            output.push_str(text);
            Ok(())
        })?;
        Ok(output)
    }

    /// Append a typed message to fixed backing, restoring its prefix on refusal or unwind.
    ///
    /// # Errors
    /// Returns catalogue-identity, missing-message, argument-formatting, rendered-byte-limit, or output-buffer memory failures.
    pub fn text_into<M: MessageContract<Catalogue = C>>(
        &self,
        message: &BoundMessage<M>,
        output: &mut Buffer<'_>,
    ) -> Result<(), LocalizationError> {
        let start = output.len();
        let mut output = std::mem::DropGuard::new(output, move |output| output.truncate(start));
        self.write_text(message, |text| {
            output
                .extend_from_slice(text.as_bytes())
                .map_err(LocalizationError::Memory)
        })?;
        let _ = std::mem::DropGuard::dismiss(output);
        Ok(())
    }

    /// Format a typed message under this pinned catalog generation into a bounded append destination.
    ///
    /// # Errors
    /// Returns catalogue lookup, missing-message, formatting, or append-callback failures.
    pub fn write_text<M: MessageContract<Catalogue = C>>(
        &self,
        message: &BoundMessage<M>,
        mut append: impl FnMut(&str) -> Result<(), LocalizationError>,
    ) -> Result<(), LocalizationError> {
        let catalog = self
            .catalog
            .as_ref()
            .map_err(|error| LocalizationError::Memory(*error))?;
        if catalog.identity.as_ref() != M::CATALOGUE {
            return Err(LocalizationError::Definition("message catalogue".into()));
        }
        for culture in self.culture.precedence.iter() {
            if catalog.write(
                culture,
                M::KEY,
                &message.arguments,
                &self.selection.formatting,
                &mut append,
            )? {
                return Ok(());
            }
        }
        match self.missing {
            MissingMessage::Fail => Err(LocalizationError::Missing(M::KEY.into())),
            MissingMessage::Key => {
                if M::KEY.len() > catalog.limits.message_bytes.get() {
                    return Err(LocalizationError::Limit("formatted message bytes".into()));
                }
                append(M::KEY)
            }
        }
    }
    /// Enumerate the prepared merged view using the same lookup precedence. Templates
    /// remain validated metadata and do not interpolate unknown application values.
    #[must_use]
    pub fn enumerate(&self) -> BTreeMap<String, super::Template> {
        let mut output = BTreeMap::new();
        let Ok(catalog) = &self.catalog else {
            return output;
        };
        for culture in self.culture.precedence.iter().rev() {
            catalog.enumerate(culture, &mut output);
        }
        output
    }
    /// Stage selected content-language and all declared variation fields on outer
    /// replies/short circuits, using native validated `HeaderValue` construction.
    ///
    /// # Errors
    /// Returns a definition error for invalid content-language or Vary metadata,
    /// or a memory refusal if the response header map is at capacity.
    pub fn response_headers(&self, headers: &mut http::HeaderMap) -> Result<(), LocalizationError> {
        let selected = self.selection.ui.as_str();
        let value = if self.culture.content_language.as_bytes() == selected.as_bytes() {
            self.culture.content_language.clone()
        } else {
            http::HeaderValue::from_str(selected)
                .map_err(|_| LocalizationError::Definition("content language".into()))?
        };
        headers
            .try_insert(http::header::CONTENT_LANGUAGE, value)
            .map_err(|_| LocalizationError::Memory(MemoryError::CollectionReservationFailed))?;
        for name in self.selection.vary.iter() {
            headers
                .try_append(
                    http::header::VARY,
                    http::HeaderValue::from_name(name.clone()),
                )
                .map_err(|_| LocalizationError::Memory(MemoryError::CollectionReservationFailed))?;
        }
        Ok(())
    }
}

/// Typed root nesting conversion preserving checked localization configuration.
pub trait IntoLocalization<C: Send + Sync + 'static, R: Send + Sync + 'static> {
    /// Retain resource/culture/reload validation errors until host startup.
    ///
    /// # Errors
    /// Returns the selected localization configuration failure without loading resources.
    fn into_localization(self) -> Result<Localization<C, R>, LocalizationError>;
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> IntoLocalization<C, R>
    for Localization<C, R>
{
    /// Already checked descriptions remain inert.
    fn into_localization(self) -> Result<Self, LocalizationError> {
        Ok(self)
    }
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> IntoLocalization<C, R>
    for Result<Localization<C, R>, LocalizationError>
{
    /// Nested localization macro failures remain typed.
    fn into_localization(self) -> Self {
        self
    }
}

/// Update refresh status and generation identity only after a complete replacement catalog is available.
fn reloaded<C: Send + Sync + 'static>(
    old: &State<C>,
    outcome: Exit<Generation<C>, LocalizationError>,
) -> Result<(Exit<(), LocalizationError>, State<C>), LocalizationError> {
    match outcome {
        Exit::Success(catalog) => {
            let unchanged = match old.catalog.same(&catalog) {
                Ok(unchanged) => unchanged,
                Err(error) => return reload_failed(old, error),
            };
            if unchanged {
                Ok((
                    Exit::Success(()),
                    State {
                        catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
                        status: CatalogStatus {
                            generation: old.status.generation,
                            failure: None,
                        },
                    },
                ))
            } else {
                match old.status.generation.checked_add(1) {
                    None => Ok((
                        Exit::Fail(LocalizationError::GenerationOverflow),
                        State {
                            catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
                            status: CatalogStatus {
                                generation: old.status.generation,
                                failure: Some(LocalizationError::GenerationOverflow),
                            },
                        },
                    )),
                    Some(generation) => Ok((
                        Exit::Success(()),
                        State {
                            catalog,
                            status: CatalogStatus {
                                generation,
                                failure: None,
                            },
                        },
                    )),
                }
            }
        }
        Exit::Fail(error) => reload_failed(old, error),
        Exit::Die(defect) => Ok((
            Exit::Die(defect),
            State {
                catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
                status: old.status.clone(),
            },
        )),
        Exit::Interrupted => Ok((
            Exit::Interrupted,
            State {
                catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
                status: old.status.clone(),
            },
        )),
        Exit::FinalizationFailed(failure) => Ok((
            Exit::FinalizationFailed(failure),
            State {
                catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
                status: old.status.clone(),
            },
        )),
    }
}

/// Retain the last valid catalog generation while recording the failed refresh status.
fn reload_failed<C: Send + Sync + 'static>(
    old: &State<C>,
    error: LocalizationError,
) -> Result<(Exit<(), LocalizationError>, State<C>), LocalizationError> {
    let status_error = error.clone();
    Ok((
        Exit::Fail(error),
        State {
            catalog: old.catalog.try_clone().map_err(LocalizationError::Memory)?,
            status: CatalogStatus {
                generation: old.status.generation,
                failure: Some(status_error),
            },
        },
    ))
}
