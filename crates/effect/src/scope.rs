//! Lifetime ownership and ordered asynchronous finalization.
#![doc = include_str!("scope/README.md")]

use crate::LibraryDefect;
use crate::internal::runtime_storage::{Consume, Once, Settlement};
use crate::memory::{FrameReservation, MemoryError, RuntimeFrame};

/// Child execution ownership and outcome mapping within a resource scope.
pub mod child;
mod link;
mod owner;
/// Prepared scope admission, resource bindings, and close drivers.
pub mod prepared;
mod storage;
mod typed_release;
use crate::internal::notification::notify_all;
use crate::internal::runtime::{self, Finish, Step};
use crate::{Defect, Effect, Exit, Release, ResourceBinding, ResourceValue};
use event_listener::Event;
use link::ScopeLink;
pub use prepared::PreparedScopeEntry;
pub use prepared::{
    AdmittedScopedAcquisition, PreparedCheckpoint, PreparedCleanupDemand, PreparedCloseWait,
    PreparedFutureResourceBinding, PreparedFutureResourcePlan, PreparedRelease,
    PreparedReleasePlan, PreparedResourceBinding, PreparedResourceDemand, PreparedResourcePlan,
    PreparedResourceValue, PreparedScope, PreparedScopeAdmissionError, PreparedScopeClose,
    PreparedScopeCloseDemand, PreparedScopeDemand, PreparedScopeLimits, PreparedScopeOwner,
    PreparedScopePool,
};
use std::sync::Arc;
#[cfg(test)]
use std::sync::Mutex;

/// Weak scope registration handle allowing a settled unit child to retire its finalizer.
pub struct UnitRetirement<E: Send + 'static> {
    // A weak link prevents the Fiber retained by its finalizer from retaining
    // the scope. The cookie is compared only; the finalizer owns the Fiber
    // while it is present, so its address cannot be reused for another entry.
    /// Non-owning scope link avoiding a finalizer-to-fiber ownership cycle.
    scope: owner::WeakOwner<E>,
    /// Compared identity of the registered finalizer while its fiber remains owned.
    tag: usize,
}
impl<E: Send + 'static> UnitRetirement<E> {
    /// Remove this child finalizer if scope close has not already claimed it.
    pub(crate) fn retire(self) {
        let Some(scope) = self.scope.upgrade() else {
            return;
        };
        let removed = {
            let mut state = scope.inner().state.lock();
            if state.phase == Phase::Open {
                state.finalizers.remove_tag(self.tag)
            } else {
                None
            }
        };
        // Scope close may already have taken the entry. In that case its normal
        // cleanup owns it. Never run abandon or destroy captures under the gate.
        if let Some(mut registered) = removed {
            registered.abandon = None;
            drop(registered);
        }
    }
}
pub use storage::{FinalizerBatch, Registration};

/// Typed registered used by scope.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Registered<E: Send + 'static> {
    operation: Option<Once<Finish<(), E>, Step>>,
    abandon: Option<Once<(), ()>>,
    retirement_tag: Option<usize>,
}

impl<E: Send + 'static> Registered<E> {
    pub(crate) const fn set_retirement_tag(&mut self, tag: usize) {
        self.retirement_tag = Some(tag);
    }
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Finish<(), E>) -> Step + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(callback: impl FnOnce(Finish<(), E>) -> Step + Send + 'static) -> Self {
        Self {
            operation: Some(Once::system(callback)),
            abandon: None,
            retirement_tag: None,
        }
    }

    fn from_prepared<T: Consume<Finish<(), E>, Step> + Send + 'static>(
        reservation: FrameReservation<'static, T>,
        callback: T,
    ) -> Self {
        Self {
            operation: Some(Once::prepared(reservation, callback)),
            abandon: None,
            retirement_tag: None,
        }
    }

    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce(Finish<(), E>) -> Step + Send + 'static`): The callback invoked by this operation.
    /// - `abandon` (`impl FnOnce() + Send + 'static`): The abandon supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn with_abandon(
        callback: impl FnOnce(Finish<(), E>) -> Step + Send + 'static,
        abandon: impl FnOnce() + Send + 'static,
    ) -> Self {
        let mut registered = Self::new(callback);
        registered.abandon = Some(Once::system(move |()| abandon()));
        registered
    }

    pub(crate) fn with_prepared_abandon<T, A>(
        operation: FrameReservation<'static, T>,
        release: T,
        abandon: FrameReservation<'static, A>,
        abandoned: A,
    ) -> Self
    where
        T: Consume<Finish<(), E>, Step> + Send + 'static,
        A: Consume<(), ()> + Send + 'static,
    {
        let mut registered = Self::from_prepared(operation, release);
        registered.abandon = Some(Once::prepared(abandon, abandoned));
        registered
    }

    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `finish` (`Finish<(), E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    pub(crate) fn from_prepared_settlement<T, G, A>(
        reservation: FrameReservation<'static, Settlement<T, G>>,
        value: Settlement<T, G>,
        abandon: FrameReservation<'static, A>,
        abandoned: A,
    ) -> Self
    where
        T: Consume<Finish<(), E>, Step> + Send + 'static,
        G: Send + 'static,
        A: Consume<(), ()> + Send + 'static,
    {
        Self {
            operation: Some(Once::prepared_settlement(reservation, value)),
            abandon: Some(Once::prepared(abandon, abandoned)),
            retirement_tag: None,
        }
    }
    pub(crate) fn execute(self, finish: Finish<(), E>) -> Step {
        self.execute_with(move |frame| match frame {
            None => finish,
            Some(frame) => runtime::continuation_retained(
                move |outcome| finish.call(outcome).unwrap_or(Step::Done),
                Some(frame),
            ),
        })
    }
    pub(crate) fn execute_with(
        self,
        build: impl FnOnce(Option<RuntimeFrame>) -> Finish<(), E>,
    ) -> Step {
        self.execute_with_missing(build, runtime::finish)
    }
    pub(crate) fn execute_prepared_with(
        self,
        build: impl FnOnce(Option<RuntimeFrame>) -> Finish<(), E>,
    ) -> Step {
        self.execute_with_missing(build, |finish, outcome| {
            finish.call(outcome).unwrap_or(Step::Done)
        })
    }
    fn execute_with_missing(
        mut self,
        build: impl FnOnce(Option<RuntimeFrame>) -> Finish<(), E>,
        missing: impl FnOnce(Finish<(), E>, Exit<(), E>) -> Step,
    ) -> Step {
        self.abandon = None;
        match self.operation.take() {
            Some(callback) => callback.call_with(build).unwrap_or(Step::Done),
            None => missing(
                build(None),
                Exit::Die(Defect::from(LibraryDefect::ScopeFinalizerConsumed)),
            ),
        }
    }
}

impl<E: Send + 'static> Drop for Registered<E> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(abandon) = self.abandon.take() {
            let _ = abandon.call(());
        }
    }
}

enum RegistrationError<E: Send + 'static> {
    Closed(Registered<E>),
    Full(Registered<E>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Variants of phase used by scope.
enum Phase {
    Open,
    Closing,
    Closed,
}

/// Typed state used by scope.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct State<E: Send + 'static> {
    phase: Phase,
    prepared_waiters: prepared::closed::Waiters,
    finalizers: FinalizerBatch<E>,
    reserved_entries: usize,
    segments_in_use: usize,
    segment_limit: Option<usize>,
    outcome: Option<Exit<(), E>>,
    /// Explicit native early-close transfer awaiting its enclosing scoped owner.
    scoped_outcome_transferred: bool,
    status: ScopeCloseStatus,
}

/// Typed inner used by scope.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
enum StateLock<T> {
    #[cfg(test)]
    System(Mutex<T>),
    Prepared(crate::internal::destruction::MetadataLock<T>),
}
enum StateGuard<'a, T> {
    #[cfg(test)]
    System(std::sync::MutexGuard<'a, T>),
    Prepared(crate::internal::destruction::MetadataGuard<'a, T>),
}
impl<T> StateLock<T> {
    fn lock(&self) -> StateGuard<'_, T> {
        match self {
            #[cfg(test)]
            Self::System(lock) => StateGuard::System(
                lock.lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            Self::Prepared(lock) => StateGuard::Prepared(lock.lock()),
        }
    }
    #[cfg(test)]
    fn get_mut(&mut self) -> &mut T {
        match self {
            Self::System(lock) => lock
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
            Self::Prepared(lock) => lock.get_mut(),
        }
    }
    #[cfg(not(test))]
    const fn get_mut(&mut self) -> &mut T {
        match self {
            Self::Prepared(lock) => lock.get_mut(),
        }
    }
}
impl<T> std::ops::Deref for StateGuard<'_, T> {
    type Target = T;
    fn deref(&self) -> &T {
        match self {
            #[cfg(test)]
            Self::System(guard) => guard,
            Self::Prepared(guard) => guard,
        }
    }
}
impl<T> std::ops::DerefMut for StateGuard<'_, T> {
    fn deref_mut(&mut self) -> &mut T {
        match self {
            #[cfg(test)]
            Self::System(guard) => guard,
            Self::Prepared(guard) => guard,
        }
    }
}

struct Inner<E: Send + 'static> {
    state: StateLock<State<E>>,
    changed: Event,
}

/// Acknowledgement shared by concurrent closers. The enclosing scoped effect
/// retains and publishes the owned cleanup errors, including non-Clone errors.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScopeCloseStatus {
    /// Cleanup settled without a retained failure.
    Clean,
    /// The operation completed with a failure.
    Failed,
}

type ScopeAuthority<'a, E> = (&'a crate::memory::FramePool<'static>, fn(MemoryError) -> E);
type TaggedRelease<E, R> = Result<(Effect<(), E, R>, UnitRetirement<E>), MemoryError>;

/// Per-run dynamic finalizers. Construct with `scoped`; the enclosing effect
/// owns the canonical cleanup outcome. Cloning a handle does not extend scope.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Scope<E: Send + 'static> {
    inner: owner::Owner<E>,
}

impl<E: Send + 'static> Scope<E> {
    /// Retain the same scope generation with checked regional sharing.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
        })
    }
    /// View an existing prepared scope through the normal Scope interface. This
    /// retains its real phase/entries and the caller's recipe/error authority.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the selected recipe storage cannot be retained.
    pub fn from_prepared<R: Send + Sync + 'static>(
        scope: PreparedScope<E>,
        storage: &crate::EffectConstruction<R, E>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            inner: owner::Owner::Prepared {
                scope,
                construction: owner::Construction {
                    recipes: storage.recipes.try_clone()?,
                    on_capacity: storage.on_capacity,
                },
            },
        })
    }
    pub(crate) const fn prepared_handle(&self) -> Option<&PreparedScope<E>> {
        self.inner.prepared()
    }
    pub(crate) fn authority(&self) -> Option<ScopeAuthority<'_, E>> {
        self.inner
            .construction()
            .map(|construction| (&construction.recipes, construction.on_capacity))
    }
    pub(crate) fn unit_retirement(&self, tag: usize) -> Result<UnitRetirement<E>, MemoryError> {
        Ok(UnitRetirement {
            scope: self.inner.downgrade()?,
            tag,
        })
    }
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    const fn new_state(finalizers: FinalizerBatch<E>) -> State<E> {
        State {
            phase: Phase::Open,
            prepared_waiters: prepared::closed::Waiters::new(),
            scoped_outcome_transferred: false,
            finalizers,
            reserved_entries: 0,
            segments_in_use: 0,
            segment_limit: None,
            outcome: None,
            status: ScopeCloseStatus::Clean,
        }
    }
    #[cfg(test)]
    const fn new_inner(finalizers: FinalizerBatch<E>) -> Inner<E> {
        Inner {
            state: StateLock::System(Mutex::new(Self::new_state(finalizers))),
            changed: Event::new(),
        }
    }

    const fn new_prepared_inner(finalizers: FinalizerBatch<E>) -> Inner<E> {
        Inner {
            state: StateLock::Prepared(crate::internal::destruction::MetadataLock::new(
                Self::new_state(finalizers),
            )),
            changed: Event::new(),
        }
    }

    /// Build a fresh scope lazily on each run and await all finalizers before
    /// publishing the body outcome. Cleanup errors remain in the E channel.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `body` (`impl Fn(Self) -> Effect<A, E, R> + Send + Sync + 'static`): Application callback or effect executed inside the owning scope.
    ///
    /// # Returns
    /// Type: `Effect<A, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn scoped<A, R>(
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        body: impl Fn(Self) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
    {
        let selected = match storage.try_clone() {
            Ok(selected) => selected,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let execution = match execution.try_clone() {
            Ok(execution) => execution,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let body = match storage.capture(body) {
            Ok(body) => body,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        // A scoped Effect is an interpreter edge, not a nested async driver.
        // Admit the canonical close bundle before calling the body and hand its
        // program straight back to the trampoline with that close continuation.
        Effect::new_in(storage, move |environment, context, finish| {
            let prepare = || {
                let selected = selected.try_clone()?;
                let execution = execution.try_clone()?;
                let body = body.try_clone()?;
                let context = context.with_run_frames(execution.frames.try_clone()?)?;
                let panic = execution.reserve_panic()?;
                let owner = execution.scopes.checkout()?;
                let scope = owner.handle()?;
                let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let closing = owner.reserve_close_ordinary::<A>(pool, &context)?;
                let after = pool.reserve()?;
                Ok::<_, MemoryError>((selected, body, context, scope, closing, after, panic))
            };
            let (selected, body, context, scope, closing, after, panic) = match prepare() {
                Ok(admitted) => admitted,
                Err(error) => {
                    return finish
                        .call(runtime::capacity_failure(on_capacity, error))
                        .unwrap_or(Step::Done);
                }
            };
            let after = Once::prepared(after, move |outcome| {
                closing
                    .dispatch(outcome, runtime::prepared_graph::Continuation(finish))
                    .0
            });
            let program = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let scope =
                    crate::effect_scope! { from_prepared; scope: scope, storage: &selected, }?;
                Ok::<_, MemoryError>((body.value())(scope))
            }));
            match program {
                Ok(Ok(program)) => program.execute(environment, context, after),
                Ok(Err(error)) => after
                    .call(runtime::capacity_failure(on_capacity, error))
                    .unwrap_or(Step::Done),
                Err(payload) => after
                    .call(Exit::Die(runtime::panic_defect(panic, payload)))
                    .unwrap_or(Step::Done),
            }
        })
    }

    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `usize`.
    pub(crate) fn checkpoint(&self) -> usize {
        let state = self.inner.state.lock();
        state
            .finalizers
            .checkpoint_sequence()
            .unwrap_or_else(|| state.finalizers.len())
    }
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `checkpoint` (`usize`): The checkpoint supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Vec<Registered<E>>, Exit<A, E>>`.
    pub(crate) fn take_since<A>(&self, checkpoint: usize) -> Result<FinalizerBatch<E>, Exit<A, E>> {
        let mut state = self.inner.state.lock();
        if state.phase != Phase::Open {
            return Err(Exit::Die(Defect::from(
                LibraryDefect::ScopeRegistrationClosed,
            )));
        }
        state
            .finalizers
            .system_suffix(checkpoint)
            .ok_or_else(|| Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)))
    }
    /// Register a reusable finalizer, retaining the environment at registration.
    /// Registration after closing starts awaits this finalizer immediately and
    /// reports a defect, preserving any additional cleanup failures.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `finalizer` (`Effect<(), E, R>`): Cleanup description awaited after the primary outcome.
    ///
    /// # Returns
    /// Type: `Effect<(), E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn add_finalizer<R: Send + Sync + 'static>(
        &self,
        finalizer: Effect<(), E, R>,
    ) -> Effect<(), E, R> {
        self.add_release_factory(move || Release::from_effect(finalizer.clone()))
    }

    /// Lazily register a factory for a fresh single-use release when scope cleanup runs.
    ///
    /// Construction and execution run in protected cleanup context; a panic while
    /// constructing the release becomes a retained cleanup defect. If registration
    /// finds the scope closed, the release runs immediately. Re-executing registration
    /// creates another finalizer; the release payload itself is not cloned.
    pub fn add_release_factory<R: Send + Sync + 'static>(
        &self,
        factory: impl Fn() -> Release<E, R> + Send + Sync + 'static,
    ) -> Effect<(), E, R> {
        self.with_prepared_storage(|_, storage| {
            typed_release::register_factory(self, storage, factory)
        })
    }

    fn with_prepared_storage<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        build: impl FnOnce(&PreparedScope<E>, &crate::EffectConstruction<R, E>) -> Effect<A, E, R>,
    ) -> Effect<A, E, R> {
        let (Some(scope), Some(construction)) = (self.prepared_handle(), self.inner.construction())
        else {
            return crate::effect_die! { defect: Defect::from(LibraryDefect::RuntimeStorageRefused), };
        };
        let storage = match crate::effect! {
            construction;
            pool: &construction.recipes,
            on_capacity: construction.on_capacity,
        } {
            Ok(storage) => storage,
            Err(error) => {
                return crate::effect_fail! {
                    pool: &construction.recipes, error: error, on_capacity: construction.on_capacity,
                };
            }
        };
        build(scope, &storage)
    }

    /// Register a concrete native cleanup future with all future, protected
    /// context and rejection controls admitted before the scope accepts it.
    /// Closed scopes run the owned cleanup immediately; full scopes retain a
    /// distinct typed capacity failure alongside the cleanup outcome.
    pub fn add_release<R, F, P>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        factory: F,
    ) -> Effect<(), E, R>
    where
        R: Send + Sync + 'static,
        P: std::future::Future<Output = Exit<(), E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
    {
        typed_release::register(self, storage, cleanup, factory, None)
    }

    /// Internal affine child closure uses the same registered release engine,
    /// with retirement after the already-admitted close has actually settled.
    pub(crate) fn add_release_tagged<R, F, P>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        tag: usize,
        factory: F,
    ) -> TaggedRelease<E, R>
    where
        R: Send + Sync + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
        P: std::future::Future<Output = Exit<(), E>> + Send + 'static,
    {
        let retirement = self.unit_retirement(tag)?;
        Ok((
            typed_release::register(self, storage, cleanup, factory, Some(tag)),
            retirement,
        ))
    }

    /// Acquire into this scope with release declared before acquisition starts.
    /// Late success is owned before cancellation or a closing-scope rejection.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Additional bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `acquisition` (`Effect<T, E, R>`): The acquisition supplied to this operation.
    /// - `release` (`impl Fn(T) -> Release<E, R> + Send + Sync + 'static`): The release supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<ResourceValue<T>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn acquire<T, R>(
        &self,
        acquisition: Effect<T, E, R>,
        release: impl Fn(T) -> Release<E, R> + Send + Sync + 'static,
    ) -> Effect<ResourceValue<T>, E, R>
    where
        T: Send + Sync + 'static,
        R: Send + Sync + 'static,
    {
        let mapper = self
            .authority()
            .map(|(_, mapper)| mapper)
            .or_else(|| acquisition.capacity_mapper());
        let scope = match self.try_clone() {
            Ok(scope) => scope,
            Err(error) => {
                return mapper.map_or_else(
                    || crate::effect_die! { defect: Defect::from(error), },
                    |mapper| Effect::capacity_refused(error, mapper),
                );
            }
        };
        ResourceBinding::new(acquisition, move |value, _| release(value)).acquire_scoped(scope)
    }

    /// Reserve concrete cleanup and rejected-registration settlement before acquisition.
    pub fn acquire_future<T, R, F, P>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        acquisition: Effect<T, E, R>,
        release: F,
    ) -> Effect<ResourceValue<T>, E, R>
    where
        T: Send + Sync + 'static,
        R: Send + Sync + 'static,
        F: for<'a> Fn(T, crate::PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
            + Send
            + Sync
            + 'static,
        P: std::future::Future<Output = Exit<(), E>> + Send + 'static,
    {
        let scope = match self.try_clone() {
            Ok(scope) => scope,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::effect_resource! { binding_future; storage: storage, acquire: acquisition, release: release, }
            .acquire_scoped_with_storage(storage, cleanup, scope)
    }

    /// Close once and join the same drain from every concurrent caller.
    /// This returns an acknowledgement; cleanup errors are published by the
    /// enclosing `scoped` effect, rather than cloned into every caller.
    /// Once started, close is protected from cooperative cancellation.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<ScopeCloseStatus, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn close<R: Send + Sync + 'static>(&self) -> Effect<ScopeCloseStatus, E, R> {
        self.with_prepared_storage(PreparedScope::close_with_storage)
    }

    /// Move cleanup to a native scoped body before its observer runs. That body
    /// must retain the full exit; its enclosing scoped owner acknowledges this
    /// explicit transfer instead of attempting to consume the same errors again.
    pub(crate) fn close_scoped_owned<R: Send + Sync + 'static>(&self) -> Effect<(), E, R> {
        self.with_prepared_storage(PreparedScope::close_owned_with_storage)
    }

    /// Observe settlement without taking execution ownership or closing it.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `ScopeCloseStatus`.
    pub async fn closed(&self) -> ScopeCloseStatus {
        Self::closed_inner(&self.inner).await
    }
    async fn closed_inner(inner: &Inner<E>) -> ScopeCloseStatus {
        if let Some(status) = Self::closed_status(inner) {
            return status;
        }
        loop {
            event_listener::listener!(inner.changed => changed);
            if let Some(status) = Self::closed_status(inner) {
                return status;
            }
            changed.await;
        }
    }

    fn closed_status(inner: &Inner<E>) -> Option<ScopeCloseStatus> {
        let state = inner.state.lock();
        (state.phase == Phase::Closed).then_some(state.status)
    }

    fn status_inner(inner: &Inner<E>) -> ScopeCloseStatus {
        inner.state.lock().status
    }

    /// Reserve the returned cleanup tail before acquiring a scope-owned value.
    pub(crate) fn reserve_registration_cleanup(
        &self,
    ) -> Result<crate::CleanupFailures<E>, MemoryError> {
        self.prepared_handle()
            .ok_or(MemoryError::MissingRuntimeStorage)?
            .reserve_cleanup_buffer()
    }

    /// # Type parameters
    /// - `A`: Application value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `finalizer` (`Registered<E>`): Cleanup description awaited after the primary outcome.
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    /// - `rejection_tail`: Caller-owned cleanup storage admitted before acquiring the value.
    /// - `finish` (`Finish<A, E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    pub(crate) fn register_or_release<A: Send + 'static>(
        &self,
        finalizer: Registered<E>,
        value: A,
        rejection_tail: crate::CleanupFailures<E>,
        finish: Finish<A, E>,
    ) -> Step {
        let (finalizer, primary) = match Self::register_inner(&self.inner, finalizer) {
            Ok(()) => {
                drop(rejection_tail);
                return runtime::finish(finish, Exit::Success(value));
            }
            Err(RegistrationError::Closed(finalizer)) => (
                finalizer,
                Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
            ),
            Err(RegistrationError::Full(finalizer)) => {
                let mapper = self.authority().map(|(_, mapper)| mapper);
                (
                    finalizer,
                    runtime::frame_capacity_failure(mapper, MemoryError::NoSlot),
                )
            }
        };
        finalizer.execute_with(move |frame| {
            runtime::continuation_retained(
                move |cleanup| {
                    drop(value);
                    runtime::finish(
                        finish,
                        crate::cleanup_failures::append_reserved(primary, cleanup, rejection_tail),
                    )
                },
                frame,
            )
        })
    }

    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `finalizer` (`Registered<E>`): Cleanup description awaited after the primary outcome.
    ///
    /// # Returns
    /// Type: `Result<(), Registered<E>>`.
    pub(crate) fn try_register(&self, finalizer: Registered<E>) -> Result<(), Registered<E>> {
        Self::register_inner(&self.inner, finalizer).map_err(|error| match error {
            RegistrationError::Closed(finalizer) | RegistrationError::Full(finalizer) => finalizer,
        })
    }
    fn register_inner(
        inner: &Inner<E>,
        finalizer: Registered<E>,
    ) -> Result<(), RegistrationError<E>> {
        let mut state = inner.state.lock();
        if state.phase == Phase::Open {
            if state
                .finalizers
                .available()
                .is_some_and(|available| available <= state.reserved_entries)
                || !state.finalizers.sequence_room(state.reserved_entries)
            {
                return Err(RegistrationError::Full(finalizer));
            }
            state
                .finalizers
                .push(finalizer)
                .map_err(RegistrationError::Full)
        } else {
            Err(RegistrationError::Closed(finalizer))
        }
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`Exit<(), E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn settle_inner(inner: &Inner<E>, outcome: Exit<(), E>) {
        let replaced = {
            let mut state = inner.state.lock();
            state.status = if matches!(outcome, Exit::Success(())) {
                ScopeCloseStatus::Clean
            } else {
                ScopeCloseStatus::Failed
            };
            let replaced = state.outcome.replace(outcome);
            state.phase = Phase::Closed;
            replaced
        };
        let _prepared = prepared::closed::NotifyOnDrop { inner };
        // Phase is persisted before this check. An ordinary listener racing
        // registration must recheck Phase::Closed before waiting, so no empty
        // Event needs to initialize its global notification storage here.
        if inner.changed.total_listeners() != 0 {
            notify_all(&inner.changed);
        }
        // Recovery settlement can replace a prior user E after a wake unwinds.
        // Never destroy it under the phase gate; prepared notification remains
        // armed through its destructor as well as through existing Event wakes.
        drop(replaced);
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    /// The canonical lexical owner acknowledges cleanup already transferred by
    /// an explicit native close; it must not consume or append that exit twice.
    fn take_scoped_outcome_inner(inner: &Inner<E>) -> Exit<(), E> {
        let mut state = inner.state.lock();
        if std::mem::take(&mut state.scoped_outcome_transferred) {
            Exit::Success(())
        } else {
            state
                .outcome
                .take()
                .unwrap_or_else(|| Exit::Die(LibraryDefect::ScopeOutcomeConsumed.into()))
        }
    }

    fn take_outcome_inner(inner: &Inner<E>, transfer: bool) -> Exit<(), E> {
        let mut state = inner.state.lock();
        match state.outcome.take() {
            Some(outcome) => {
                state.scoped_outcome_transferred |= transfer;
                outcome
            }
            None => Exit::Die(Defect::from(LibraryDefect::ScopeOutcomeConsumed)),
        }
    }

    fn discard_inner(inner: &Inner<E>, work: FinalizerBatch<E>, reason: LibraryDefect) {
        // Captures invalidate outside the gate. Settling is an unwind guard,
        // not a statement skipped if a user resource destructor panics.
        let _settlement = LossSettlement { inner, reason };
        drop(work);
    }
    fn abandon_inner(inner: &Inner<E>) {
        let discarded = {
            let mut state = inner.state.lock();
            if state.phase != Phase::Open {
                return;
            }
            state.phase = Phase::Closing;
            std::mem::take(&mut state.finalizers)
        };
        Self::discard_inner(inner, discarded, LibraryDefect::ScopeOwnerDropped);
    }
}

struct LossSettlement<'a, E: Send + 'static> {
    inner: &'a Inner<E>,
    reason: LibraryDefect,
}
impl<E: Send + 'static> Drop for LossSettlement<'_, E> {
    fn drop(&mut self) {
        Scope::<E>::settle_inner(self.inner, Exit::Die(Defect::from(self.reason)));
    }
}

/// Typed drain guard used by scope.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct DrainGuard<E: Send + 'static> {
    scope: ScopeLink<E>,
    work: FinalizerBatch<E>,
    settled: bool,
}

impl<E: Send + 'static> Drop for DrainGuard<E> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled {
            // Invalidate resources synchronously before broadcasting loss;
            // deferred destruction of deep capture graphs can finish later.
            Scope::<E>::discard_inner(
                self.scope.inner(),
                std::mem::take(&mut self.work),
                LibraryDefect::ScopeCloseDriverDropped,
            );
        }
    }
}

///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `guard` (`DrainGuard<E>`): The guard supplied to this operation.
/// - `primary` (`Exit<A, E>`): The primary supplied to this operation.
/// - `cleanup` (`Exit<(), E>`): The cleanup supplied to this operation.
/// - `finish` (`Finish<A, E>`): Continuation receiving the complete terminal outcome.
///
/// # Returns
/// Type: `Step`.
/// Returns `Step`.
/// Prepared close uses independently reserved cleanup storage while retaining
/// the same phase transition and finalizer order as ordinary close.
fn drain_prepared<A: Send + 'static, E: Send + 'static>(
    mut guard: DrainGuard<E>,
    primary: Exit<A, E>,
    mut cleanup: crate::PreparedCleanupAccumulator<(), E>,
    finish: Finish<A, E>,
) -> Step {
    runtime::more(move || {
        if let Some(finalizer) = guard.work.pop() {
            finalizer.execute_with(move |frame| {
                runtime::continuation_retained(
                    move |result| {
                        cleanup.append_cleanup(result);
                        drain_prepared(guard, primary, cleanup, finish)
                    },
                    frame,
                )
            })
        } else {
            guard.scope.settle(cleanup.finish());
            guard.settled = true;
            drop(guard);
            runtime::finish(finish, primary)
        }
    })
}
