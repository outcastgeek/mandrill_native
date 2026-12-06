//! Counted immutable environment records for prepared projection/Layer seams.
//! Publication is once, before subtree work. Sharing is checked during admission;
//! last payload destruction uses the common intrusive frame retirement lane.
use super::super::OriginSnapshot;
use super::{
    Arc, AssertUnwindSafe, Bytes, Consume, Continuation, Defect, Demand, Description, Exit, Finish,
    FramePool, FrameReservation, Invoke, Layout, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, RegionId, Spec, Step, Transition, catch_unwind, output_origin_reserve,
    output_origin_shape,
};
use crate::memory::{RetainedFrameValue, SharedRuntimeFrame};
use std::cell::UnsafeCell;
use std::sync::RwLock;

// Payload descendants complete before the actual source node footer, including
// when the environment is retained from a different root's output chain.
/// Owned backing retained for this execution step.
type Record<R, V, E> = RetainedFrameValue<RwLock<Option<R>>, PreparedRunContext<V, E>>;
/// Footer owner retained until the pending retirement phase.
struct PendingFooter<V: Send + 'static, E: Send + 'static> {
    /// Failure origin retained for publication and diagnostics.
    origin: UnsafeCell<Option<OriginSnapshot>>,
    /// Execution context kept alive until this payload retires.
    _context: PreparedRunContext<V, E>,
}
// SAFETY: origin is installed only through the sole publisher, under the
// value-publication gate; footer destruction starts only after the last view.
unsafe impl<V: Send, E: Send> Send for PendingFooter<V, E> {}
unsafe impl<V: Send, E: Send> Sync for PendingFooter<V, E> {}
/// Admitted record holding the pending operation and its owner.
type PendingRecord<R, V, E> = RetainedFrameValue<RwLock<Option<R>>, PendingFooter<V, E>>;
/// Typed callback attaching the selected failure origin.
type InstallOrigin = fn(&SharedRuntimeFrame, OriginSnapshot) -> Option<OriginSnapshot>;
/// Counted record retaining shared ownership across views.
struct SharedRecord<R: Send + Sync + 'static> {
    /// Ownership handle keeping the referenced backing alive.
    owner: SharedRuntimeFrame,
    /// Concrete operation used to access the retained value.
    access: for<'a> fn(&'a SharedRuntimeFrame) -> &'a RwLock<Option<R>>,
}
/// Project the retained value after verifying its publication.
fn access<R: Send + Sync + 'static, V: Send + 'static, E: Send + 'static>(
    owner: &SharedRuntimeFrame,
) -> &RwLock<Option<R>> {
    // SAFETY: reserve pairs this function only with the exact typed Record cell;
    // it is immutable except for the value's own lock and retained through views.
    unsafe { Record::<R, V, E>::value_pointer(owner.pointer().cast()).as_ref() }
}
impl<R: Send + Sync + 'static> SharedRecord<R> {
    /// Retain another owner, returning an error if ownership cannot be acquired.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            access: self.access,
        })
    }
    /// Access the value selected by the supplied handle.
    fn get(&self) -> &RwLock<Option<R>> {
        (self.access)(&self.owner)
    }
}
/// Retained graph environment handle supporting explicit origin ownership and late publication.
pub struct Environment<R: Send + Sync + 'static> {
    /// Ownership handle keeping the referenced backing alive.
    owner: Owner<R>,
}
/// Backing retained by the current execution owner.
enum Owner<R: Send + Sync + 'static> {
    /// Use an environment supplied by an existing external owner.
    External(#[doc = "Counted external owner of the environment."] Arc<R>),
    /// Keep the concrete environment in the prepared record.
    Prepared(#[doc = "Prepared record holding the environment itself."] SharedRecord<R>),
    /// Keep shared environment ownership in the prepared record.
    Shared(#[doc = "Prepared record holding the counted environment owner."] SharedRecord<Arc<R>>),
}
/// Exclusive authority to install or retire the published value.
pub(super) struct Publisher<R: Send + Sync + 'static> {
    /// Owner retaining the corresponding runtime record.
    record: SharedRecord<R>,
}
/// One-shot publication authority for an actual pre-held typed environment
/// record. Publishing moves R; no R clone or new Arc allocation is performed.
pub struct PreparedEnvironmentPublisher<R: Send + Sync + 'static> {
    /// Owner retaining the corresponding runtime record.
    record: SharedRecord<R>,
    /// Callback that attaches the selected failure origin.
    install_origin: InstallOrigin,
}
impl<R: Send + Sync + 'static> PreparedEnvironmentPublisher<R> {
    /// Install the selected value before polling the admitted body. Its producer
    /// must transfer actual transitive ownership, not a pointer-sized allowance.
    pub fn publish(self, value: R) {
        let old = self
            .record
            .get()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(value);
        drop(old);
    }
    /// Publish the supplied result using its selected ownership.
    pub(super) fn publish_from(self, value: R, origin: OriginSnapshot) {
        let mut gate = self
            .record
            .get()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let previous_origin = (self.install_origin)(&self.record.owner, origin);
        let previous = gate.replace(value);
        drop(gate);
        drop(previous);
        drop(previous_origin);
    }
}
impl<R: Send + Sync + 'static> Environment<R> {
    /// Construct a graph environment view retaining the caller's counted owner.
    pub(super) const fn external(value: Arc<R>) -> Self {
        Self {
            owner: Owner::External(value),
        }
    }
    /// Compute the prepared backing demand for the selected operation.
    pub(super) fn demand<V: Send + 'static, E: Send + 'static>() -> Demand {
        let mut demand = Demand::cell::<Record<R, V, E>>(false);
        demand.origin_frames = 1;
        demand
    }
    /// Admit the concrete backing required by this operation.
    pub(super) fn reserve<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<(Publisher<R>, Self), MemoryError> {
        let selection = context.persistent_selection()?;
        let (context, frames) = selection
            .as_ref()
            .map_or((context, frames), |(context, frames)| (context, frames));
        let frame = frames.reserve::<Record<R, V, E>>()?;
        let record = SharedRecord {
            owner: frame.share_parts(RwLock::new(None), context.try_clone()?),
            access: access::<R, V, E>,
        };
        let view = record.try_clone()?;
        Ok((
            Publisher { record },
            Self {
                owner: Owner::Prepared(view),
            },
        ))
    }
    /// Compute backing demand for a pending concrete environment value.
    pub(super) fn pending_demand<V: Send + 'static, E: Send + 'static>() -> Demand {
        let mut demand = Demand::cell::<PendingRecord<R, V, E>>(false);
        demand.origin_frames = 1;
        demand
    }
    /// Reserve backing for an environment published after admission.
    pub(super) fn reserve_pending<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<(PreparedEnvironmentPublisher<R>, Self), MemoryError> {
        /// Access the published environment value when its pending owner is initialized.
        fn pending_access<R: Send + Sync + 'static, V: Send + 'static, E: Send + 'static>(
            owner: &SharedRuntimeFrame,
        ) -> &RwLock<Option<R>> {
            // SAFETY: exact private PendingRecord constructor/vtable pairing.
            unsafe { PendingRecord::<R, V, E>::value_pointer(owner.pointer().cast()).as_ref() }
        }
        /// Install the initialized value into its admitted backing.
        fn install<R: Send + Sync + 'static, V: Send + 'static, E: Send + 'static>(
            owner: &SharedRuntimeFrame,
            origin: OriginSnapshot,
        ) -> Option<OriginSnapshot> {
            // SAFETY: exact pending-record pair, sole publisher holds its value
            // publication gate. Footer is live; no mutable payload projection.
            let footer = unsafe {
                PendingRecord::<R, V, E>::footer_pointer(owner.pointer().cast()).as_ref()
            };
            unsafe { (*footer.origin.get()).replace(origin) }
        }
        let selection = context.persistent_selection()?;
        let (context, frames) = selection
            .as_ref()
            .map_or((context, frames), |(context, frames)| (context, frames));
        let record = SharedRecord {
            owner: frames.reserve::<PendingRecord<R, V, E>>()?.share_parts(
                RwLock::new(None),
                PendingFooter {
                    origin: UnsafeCell::new(None),
                    _context: context.try_clone()?,
                },
            ),
            access: pending_access::<R, V, E>,
        };
        let view = record.try_clone()?;
        Ok((
            PreparedEnvironmentPublisher {
                record,
                install_origin: install::<R, V, E>,
            },
            Self {
                owner: Owner::Prepared(view),
            },
        ))
    }
    /// Compute backing demand for late publication of a counted environment.
    pub(super) fn shared_pending_demand<V: Send + 'static, E: Send + 'static>() -> Demand {
        Environment::<Arc<R>>::pending_demand::<V, E>()
    }
    /// Reserve backing for a counted environment published after admission.
    pub(super) fn reserve_shared_pending<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<(PreparedEnvironmentPublisher<Arc<R>>, Self), MemoryError> {
        let (publisher, environment) = Environment::<Arc<R>>::reserve_pending(frames, context)?;
        match environment.owner {
            Owner::Prepared(record) => Ok((
                publisher,
                Self {
                    owner: Owner::Shared(record),
                },
            )),
            Owner::External(_) | Owner::Shared(_) => Err(MemoryError::UnsupportedRunContract),
        }
    }
    /// Retain the same external or prepared backing without converting a
    /// projected environment to a System Arc. Native futures use this checked
    /// companion when more than one owned environment view is required.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: match &self.owner {
                Owner::External(value) => Owner::External(Arc::clone(value)),
                Owner::Prepared(record) => Owner::Prepared(record.try_clone()?),
                Owner::Shared(record) => Owner::Shared(record.try_clone()?),
            },
        })
    }
    /// Compare environment handles using their retained backing identity.
    fn identity(&self) -> (u8, usize) {
        match &self.owner {
            Owner::External(value) => (0, Arc::as_ptr(value).addr()),
            Owner::Prepared(record) => (1, record.owner.pointer().as_ptr().addr()),
            Owner::Shared(record) => (2, record.owner.pointer().as_ptr().addr()),
        }
    }
    /// Identify the environment owner used when reserving an origin record.
    pub(in crate::internal::runtime::prepared) fn origin_key(
        &self,
    ) -> super::super::retention::EnvironmentKey {
        let (kind, address) = self.identity();
        super::super::retention::EnvironmentKey {
            kind,
            address,
            ty: std::any::TypeId::of::<R>(),
        }
    }
    /// Borrow two retained environments without cloning or allocating. Aliases
    /// take their publication lock only once; distinct records are locked in
    /// stable address order. References cannot escape the callback. As with
    /// `with`, the callback must not await or retire either borrowed record.
    pub fn with_pair<S: Send + Sync + 'static, T>(
        &self,
        other: &Environment<S>,
        access: impl FnOnce(&R, &S) -> T,
    ) -> Result<T, Defect> {
        let left = self.identity();
        let right = other.identity();
        if left == right {
            // A safe shared record/Arc can alias only its original concrete
            // type. Checked Any borrowing avoids a raw cross-type projection.
            return self.with(|value| {
                (value as &dyn std::any::Any)
                    .downcast_ref::<S>()
                    .map(|other| access(value, other))
                    .ok_or_else(|| {
                        Defect::from(crate::LibraryDefect::PreparedEnvironmentAliasMismatch)
                    })
            })?;
        }
        if left < right {
            self.with(|left| other.with(|right| access(left, right)))?
        } else {
            other.with(|right| self.with(|left| access(left, right)))?
        }
    }
    /// Borrow the selected environment synchronously. A projected value remains
    /// behind its publication gate; no borrowed reference can escape this call.
    /// The callback must not await or attempt to retire this same environment.
    pub fn with<T>(&self, access: impl FnOnce(&R) -> T) -> Result<T, Defect> {
        match &self.owner {
            Owner::External(value) => Ok(access(value)),
            Owner::Shared(record) => {
                let value = record
                    .get()
                    .read()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                value
                    .as_ref()
                    .map(|value| access(value.as_ref()))
                    .ok_or_else(|| {
                        Defect::from(crate::LibraryDefect::PreparedEnvironmentUnpublished)
                    })
            }
            Owner::Prepared(record) => {
                let value = record
                    .get()
                    .read()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                value.as_ref().map(access).ok_or_else(|| {
                    Defect::from(crate::LibraryDefect::PreparedEnvironmentUnpublished)
                })
            }
        }
    }
}
impl<R: Send + Sync + 'static> Publisher<R> {
    /// Retain another owner, returning an error if ownership cannot be acquired.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            record: self.record.try_clone()?,
        })
    }
    /// Transfer the stored value out of its owner.
    pub(super) fn take(&self) -> Option<R> {
        self.record
            .get()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
    /// Install the initialized value for subsequent access.
    pub(super) fn install(&self, value: R) {
        let old = self
            .record
            .get()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(value);
        // Any owned environment destructor runs outside the record gate.
        drop(old);
    }
}

/// Description projecting the outer environment for a nested typed program.
pub struct Provided<N, F, I> {
    /// Concrete program to execute when this state is dispatched.
    program: N,
    /// Callback projecting the selected environment or value.
    project: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> I>,
}
/// Construct a description projecting the outer environment for a nested program.
pub fn provide_some<N, F, I>(program: N, project: F) -> Provided<N, F, I>
where
    N: Description,
    F: FnOnce(&I) -> N::Env + Send + 'static,
    I: Send + Sync + 'static,
{
    Provided {
        program,
        project,
        marker: PhantomData,
    }
}
impl<N, F, I> Description for Provided<N, F, I>
where
    N: Description,
    F: FnOnce(&I) -> N::Env + Send + 'static,
    I: Send + Sync + 'static,
{
}
/// Reserved projection entry and nested-program state for environment provision.
pub struct ProvidedAdmission<N: Description, F, I: Send + Sync + 'static, V: Send + 'static>
where
    F: FnOnce(&I) -> N::Env + Send + 'static,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, ProvidedEntry<N, F, I, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: ProvidedControls<N, I, V>,
}
/// Backing retained after the environment has been provided.
struct ProvidedControls<N: Description, I: Send + Sync + 'static, V: Send + 'static> {
    /// Environment retained for the duration of this operation.
    environment: Environment<I>,
    /// Exclusive publishing authority for an admitted value.
    publisher: Publisher<N::Env>,
    /// Operation or admitted storage for the body phase.
    body: N::Admission<V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the program and retained provided-environment state.
struct ProvidedEntry<N: Description, F, I: Send + Sync + 'static, V: Send + 'static>
where
    F: FnOnce(&I) -> N::Env + Send + 'static,
{
    /// Concrete executable description selected for this phase.
    description: Provided<N, F, I>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Admitted controls carried into the next execution phase.
    controls: ProvidedControls<N, I, V>,
}
impl<N, F, I, V> Consume<(), Step> for ProvidedEntry<N, F, I, V>
where
    N: Description,
    F: FnOnce(&I) -> N::Env + Send + 'static,
    I: Send + Sync + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.controls
            .context
            .root
            .contexts
            .protected_failure(self.controls.context.id, false);
        let result = if self.controls.context.is_cancelled() {
            Err(Exit::Interrupted)
        } else {
            catch_unwind(AssertUnwindSafe(|| {
                self.controls.environment.with(self.description.project)
            }))
            .unwrap_or_else(|panic| Err(super::super::panic_defect(self.controls.panic, panic)))
            .map_err(Exit::Die)
        };
        match result {
            Ok(environment) => {
                self.controls.publisher.install(environment);
                self.description
                    .program
                    .dispatch(self.controls.body, Continuation(self.finish))
                    .0
            }
            Err(outcome) => Step::More(Once::prepared(
                self.controls.failed,
                Invoke {
                    outcome,
                    finish: self.finish,
                },
            )),
        }
    }
}
impl<N, F, I> Spec for Provided<N, F, I>
where
    N: Description,
    F: FnOnce(&I) -> N::Env + Send + 'static,
    I: Send + Sync + 'static,
{
    /// Success value produced by this description.
    type Value = N::Value;
    /// Expected failure type carried by this description.
    type Error = N::Error;
    /// Environment required by this description.
    type Env = I;
    /// Reusable provisioned backing required by this description.
    type Storage = N::Storage;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = ProvidedAdmission<N, F, I, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        N::provision::<V>(memory, region, capacity, frames, cleanup)
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        N::storage_bytes::<V>(capacity, layout)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            N::shape::<V>()?
                .add(Environment::<N::Env>::demand::<V, N::Error>())?
                .add(Demand::cell::<ProvidedEntry<N, F, I, V>>(false))?
                .add(Demand::cell::<Invoke<N::Value, N::Error>>(true))?
                .add(Demand::panic_sites(1))
        })();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        N::scope_finalizers()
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
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            // Full owned O record and ALL subtree owners exist before projection.
            let (publisher, body_environment) = Environment::<N::Env>::reserve(frames, context)?;
            Ok(ProvidedAdmission {
                entry: frames.reserve()?,
                controls: ProvidedControls {
                    environment: environment.try_clone()?,
                    publisher,
                    body: N::reserve_scoped(
                        frames,
                        storage,
                        &body_environment,
                        context,
                        enclosing,
                        enclosing_cleanup,
                    )?,
                    failed: frames.reserve()?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
            })
        })();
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
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<I>,
        context: &PreparedRunContext<V, N::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            // Full owned O record and ALL subtree owners exist before projection.
            let (publisher, body_environment) = Environment::<N::Env>::reserve(frames, context)?;
            Ok(ProvidedAdmission {
                entry: frames.reserve()?,
                controls: ProvidedControls {
                    environment: environment.try_clone()?,
                    publisher,
                    body: N::reserve(frames, storage, &body_environment, context)?,
                    failed: frames.reserve()?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
            })
        })();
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
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            ProvidedEntry {
                description: self,
                finish: finish.0,
                controls: admission.controls,
            },
        )))
    }
}
