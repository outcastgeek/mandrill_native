//! Typed future binding used by procedural macro expansion.

use super::runtime::{self, Context};
use super::workflow::Workflow;
use crate::{
    Defect, Effect, Exit, LibraryDefect, NativeContext, ResourceBinding, ResourceValue, Scope,
};
use std::future::{Future, poll_fn};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::Poll;

/// Generated-code bridge. Contains run-derived state, never provider settings.
#[doc(hidden)]
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct MacroContext<E: Send + 'static, R: Send + Sync + 'static> {
    /// Environment made available to the operation.
    env: Arc<R>,
    /// Execution context retained across this operation.
    context: Context,
    /// Scope authority retained through this operation.
    scope: Scope<E>,
}
/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    /// Seals asynchronous macro bindings to supported future operations.
    pub trait Sealed {}
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::Effect<A, E, R>
    {
    }
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::ResourceBinding<T, E, R>
    {
    }
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::ResourceAdmission<T, E, R>
    {
    }
}
#[doc(hidden)]
/// Sealed binding contract used by the asynchronous Effect macro expansion.
pub trait AsyncBindable<E: Send + 'static, R: Send + Sync + 'static>: sealed::Sealed {
    /// Value admitted by this sealed macro binding.
    type Value: Send + 'static;
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<Self::Value, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn into_scoped_effect(self, scope: Scope<E>) -> Effect<Self::Value, E, R>;
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> AsyncBindable<E, R>
    for Effect<A, E, R>
{
    /// Type alias for value in internal macro future.
    type Value = A;
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Self`.
    fn into_scoped_effect(self, _: Scope<E>) -> Self {
        self
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> AsyncBindable<E, R>
    for ResourceBinding<T, E, R>
{
    /// Type alias for value in internal macro future.
    type Value = ResourceValue<T>;
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `scope` (`Scope<E>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<Self::Value, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn into_scoped_effect(self, scope: Scope<E>) -> Effect<Self::Value, E, R> {
        self.acquire_scoped(scope)
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> AsyncBindable<E, R>
    for crate::ResourceAdmission<T, E, R>
{
    /// Success value produced by this description.
    type Value = crate::AdmittedScopedAcquisition<T, E, R>;
    /// Bind the admitted resource acquisition to the supplied scope.
    fn into_scoped_effect(self, scope: Scope<E>) -> Effect<Self::Value, E, R> {
        self.into_effect(scope)
    }
}
/// Affine checkpoint over the same ordinary/prepared scope engine.
#[doc(hidden)]
pub enum MacroCheckpoint<E: Send + 'static> {
    /// Ordinary system-allocated storage for this operation.
    System(#[doc = "Entry index marking the checkpoint in the ordinary scope."] usize),
    /// Representation backed by explicitly prepared storage.
    Prepared(
        #[doc = "Exclusive frame retaining the admitted checkpoint controls."]
        crate::memory::PinnedValue<'static, StoredCheckpoint<E>>,
    ),
}
impl<E: Send + 'static> MacroCheckpoint<E> {
    /// Required work-frame layout for the prepared checkpoint's exclusive owner.
    /// Provision one additional live frame per active prepared macro checkpoint,
    /// alongside its existing terminal, cleanup-control and protected-context storage.
    /// The owner is reserved before checkpoint capture and nested body execution;
    /// layout or capacity refusal follows the scope's admission error mapper.
    #[must_use]
    pub const fn prepared_layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<StoredCheckpoint<E>>()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> MacroContext<E, R> {
    /// Construct a bridge borrowing the existing execution authority and an externally owned scope.
    /// No cleanup is performed here: the caller owns closing that scope.
    pub(crate) const fn with_scope(env: Arc<R>, context: Context, scope: Scope<E>) -> Self {
        Self {
            env,
            context,
            scope,
        }
    }

    /// Share the existing owner scope when a typed domain adapter registers a binding.
    pub(crate) fn scope(&self) -> Result<Scope<E>, crate::memory::MemoryError> {
        self.scope.try_clone()
    }

    /// Retain the environment, execution context, and current scope together.
    pub(crate) fn try_share(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            env: Arc::clone(&self.env),
            context: self.context.try_capture()?,
            scope: self.scope.try_clone()?,
        })
    }
    /// Borrow the scope retained by this macro context.
    pub(crate) const fn scope_ref(&self) -> &Scope<E> {
        &self.scope
    }

    /// Borrow the frame pool selected for this operation.
    pub(crate) fn frames(&self) -> Option<&crate::memory::FramePool<'static>> {
        self.context.frames()
    }

    /// Sequence the next macro-expanded step after a successful Effect result.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `P`: Payload type. Bounds: `AsyncBindable<E, R>`.
    /// - `A`: Application value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `program` (`P`): Lazy Effect description executed or transformed here.
    ///
    /// # Returns
    /// Type: `Result<P::Value, Exit<A, E>>`.
    ///
    /// # Errors
    /// Returns the program's nonsuccess `Exit`, or the existing admission-policy failure if scope/context retention or required execution storage is refused.
    pub async fn bind<P: AsyncBindable<E, R>, A: Send + 'static>(
        &self,
        program: P,
    ) -> Result<P::Value, Exit<A, E>> {
        if let Some((_, mapper)) = self.scope.authority() {
            let prepare = (|| {
                let pool = self
                    .context
                    .frames()
                    .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                let terminal = runtime::PreparedNestedReservation::<P::Value, E>::reserve(pool)?;
                let scope = self.scope.try_clone()?;
                let context = self.context.try_capture()?;
                Ok::<_, crate::memory::MemoryError>((terminal, scope, context))
            })();
            let (terminal, scope, context) = match prepare {
                Ok(prepared) => prepared,
                Err(error) => return Err(runtime::capacity_failure(mapper, error)),
            };
            let program = program.into_scoped_effect(scope);
            return runtime::evaluate_composed_reserved(&self.context, terminal, |finish| {
                program.execute(Arc::clone(&self.env), context, finish)
            })
            .await
            .into_failure();
        }
        let scope = self
            .scope
            .try_clone()
            .map_err(|error| runtime::frame_capacity_failure(None, error))?;
        runtime::evaluate_composed(
            program.into_scoped_effect(scope),
            Arc::clone(&self.env),
            &self.context,
        )
        .await
        .into_failure()
    }
    /// Observe cancellation at a macro-generated execution boundary.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `MacroCheckpoint<E>`.
    /// Prepared checkpoints additionally retain one work frame with
    /// [`MacroCheckpoint::prepared_layout`] until release or abandonment.
    ///
    /// # Errors
    /// Returns an admission-policy failure if prepared checkpoint storage or protected-context capture is refused, or a defect if its interpreter authority is missing.
    pub fn checkpoint<A: Send + 'static>(&self) -> Result<MacroCheckpoint<E>, Exit<A, E>> {
        let Some(prepared) = self.scope.prepared_handle() else {
            return Ok(MacroCheckpoint::System(self.scope.checkpoint()));
        };
        let Some((_, mapper)) = self.scope.authority() else {
            return Err(Exit::Die(LibraryDefect::MissingInterpreterOutcome.into()));
        };
        let reserve = (|| {
            let pool = self
                .context
                .frames()
                .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
            let owner = pool.reserve::<StoredCheckpoint<E>>()?;
            let terminal = runtime::PreparedNestedReservation::<(), E>::reserve(pool)?;
            let checkpoint = prepared.reserve_checkpoint(pool)?;
            let context = self.context.try_protected()?;
            Ok::<_, crate::memory::MemoryError>(MacroCheckpoint::Prepared(owner.initialize(
                StoredCheckpoint {
                    checkpoint,
                    context,
                    terminal,
                },
            )))
        })();
        reserve.map_err(|error| runtime::capacity_failure(mapper, error))
    }
    /// End this claim or lease and return its settlement status.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `checkpoint` (`usize`): The checkpoint supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), Exit<A, E>>`.
    ///
    /// # Errors
    /// Returns a protected-context admission failure, a checkpoint extraction failure or the nonsuccess outcome from executing its releases.
    pub async fn release<A: Send + 'static>(
        &self,
        checkpoint: MacroCheckpoint<E>,
    ) -> Result<(), Exit<A, E>> {
        let checkpoint = match checkpoint {
            MacroCheckpoint::Prepared(checkpoint) => {
                return checkpoint.into_inner().release().await;
            }
            MacroCheckpoint::System(checkpoint) => checkpoint,
        };
        // Retain protected cleanup before removing the pending finalizers.
        let mapper = self.scope.authority().map(|(_, mapper)| mapper);
        let context = self
            .context
            .try_protected_context()
            .map_err(|error| runtime::frame_capacity_failure(mapper, error))?;
        let releases = self.scope.take_since(checkpoint)?;
        if releases.is_empty() {
            return Ok(());
        }
        evaluate(
            release_work(releases, Exit::Success(())),
            Arc::clone(&self.env),
            &context,
        )
        .await
        .into_failure()
    }
    /// Yield execution so long-running macro control flow remains cooperative.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Result<(), Exit<A, E>>`.
    ///
    /// # Errors
    /// Returns `Exit::Interrupted` if cooperative cancellation is requested at this execution boundary.
    pub async fn cooperate<A: Send + 'static>(&self) -> Result<(), Exit<A, E>> {
        /// Variants of turn used by internal macro future.
        enum Turn {
            /// Suspend progression so that the next transition can be polled later.
            Yield,
            /// Resume the operation with its retained controls.
            Resume,
        }
        let mut turn = Turn::Yield;
        poll_fn(|cx| {
            if self.context.cancelled() {
                return Poll::Ready(Err(Exit::Interrupted));
            }
            match turn {
                Turn::Yield => {
                    turn = Turn::Resume;
                    cx.waker().wake_by_ref();
                    Poll::Pending
                }
                Turn::Resume => Poll::Ready(Ok(())),
            }
        })
        .await
    }
}
///
/// # Type parameters
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `releases` (`FinalizerBatch<E>`): Owned ordinary or physically reserved cleanup batch.
/// - `cleanup` (`Exit<(), E>`): The cleanup supplied to this operation.
///
/// # Returns
/// Type: `Workflow<(), E, R>`.
/// Returns `Workflow<(), E, R>`.
pub fn release_work<E: Send + 'static, R: Send + Sync + 'static>(
    mut releases: crate::scope::FinalizerBatch<E>,
    cleanup: Exit<(), E>,
) -> Workflow<(), E, R> {
    Workflow::new(move |env, context, finish| match releases.pop() {
        Some(release) => release.execute_with(move |frame| {
            runtime::continuation_retained(
                move |result| {
                    release_work(releases, super::outcome::append_cleanup(cleanup, result))
                        .execute(env, context, finish)
                },
                frame,
            )
        }),
        None => runtime::finish(finish, cleanup),
    })
}
///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `workflow` (`Workflow<A, E, R>`): The workflow supplied to this operation.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
///
/// # Returns
/// Type: `Exit<A, E>`.
/// Returns `Exit<A, E>`.
async fn evaluate<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    workflow: Workflow<A, E, R>,
    env: Arc<R>,
    context: &Context,
) -> Exit<A, E> {
    let candidate = Mutex::new(Some(workflow));
    let program = Effect::new(move |env, context, finish| {
        let workflow = candidate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        match workflow {
            Some(workflow) => workflow.execute(env, context, finish),
            None => runtime::finish(
                finish,
                Exit::Die(Defect::from(LibraryDefect::WorkflowConsumed)),
            ),
        }
    });
    runtime::evaluate_composed(program, env, context).await
}
/// Zero-overhead future selecting either an admitted inner future or a refused capacity failure.
enum ReadyOrPending<P, E> {
    /// Admitted inner future polled directly in place.
    Pending(P),
    /// Deferred capacity refusal mapped lazily on first poll.
    Refused {
        /// Application error mapper for refused capacity admission.
        mapper: fn(crate::memory::MemoryError) -> E,
        /// Underlying memory error observed during admission.
        error: crate::memory::MemoryError,
    },
    /// Terminal state after the exit has been delivered.
    Done,
}

impl<P, A, E> Future for ReadyOrPending<P, E>
where
    P: Future<Output = Exit<A, E>>,
    A: Send + 'static,
    E: Send + 'static,
{
    /// Terminal `Exit<A, E>` produced by either the inner future or deferred capacity refusal.
    type Output = Exit<A, E>;

    /// Poll the admitted future in place or materialize the deferred capacity failure.
    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<Self::Output> {
        // SAFETY: `Pending(P)` is structurally pinned once created and only replaced
        // via `Pin::set` after completion; `Refused` and `Done` are `Unpin`.
        let this = unsafe { self.get_unchecked_mut() };
        match this {
            Self::Pending(pending) => {
                // SAFETY: `pending` remains pinned at its final address until `Pin::set(Done)`.
                match unsafe { Pin::new_unchecked(pending) }.poll(cx) {
                    Poll::Pending => Poll::Pending,
                    Poll::Ready(outcome) => {
                        // SAFETY: `Pin::set` drops `P` in place before switching variants.
                        unsafe { Pin::new_unchecked(this) }.set(Self::Done);
                        Poll::Ready(outcome)
                    }
                }
            }
            Self::Refused { mapper, error } => {
                let (mapper, error) = (*mapper, *error);
                *this = Self::Done;
                Poll::Ready(runtime::capacity_failure(mapper, error))
            }
            Self::Done => Poll::Ready(Exit::Die(Defect::from(
                LibraryDefect::MissingInterpreterOutcome,
            ))),
        }
    }
}

/// Zero-overhead future for a one-shot workflow factory, overlapping startup and polling states.
#[allow(clippy::large_enum_variant)]
enum OnceWorkflow<F, P, E: Send + 'static, R: Send + Sync + 'static> {
    /// Deferred startup state before the first poll invokes the one-shot factory.
    Init {
        /// One-shot workflow factory invoked on first poll.
        factory: F,
        /// Macro context transferred into the factory on first poll.
        context: MacroContext<E, R>,
    },
    /// Active workflow future polled in place.
    Pending(P),
    /// Terminal or already-consumed state.
    Consumed,
}

impl<A, E, R, F, P> Future for OnceWorkflow<F, P, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: FnOnce(MacroContext<E, R>) -> P,
    P: Future<Output = Exit<A, E>>,
{
    /// Terminal `Exit<A, E>` produced by the one-shot workflow.
    type Output = Exit<A, E>;

    /// Invoke the one-shot factory lazily on first poll and drive its future in place.
    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<Self::Output> {
        // SAFETY: only `Pending(P)` is structurally pinned; `Init` is consumed before
        // `Pending(P)` is placed at its final address and pinned.
        let this = unsafe { self.get_unchecked_mut() };
        if matches!(this, Self::Init { .. }) {
            let Self::Init { factory, context } = std::mem::replace(this, Self::Consumed) else {
                return Poll::Ready(Exit::Die(LibraryDefect::WorkflowConsumed.into()));
            };
            *this = Self::Pending(factory(context));
        }
        match this {
            Self::Pending(pending) => {
                // SAFETY: `pending` remains pinned at its final address until `Pin::set(Consumed)`.
                match unsafe { Pin::new_unchecked(pending) }.poll(cx) {
                    Poll::Pending => Poll::Pending,
                    Poll::Ready(outcome) => {
                        // SAFETY: `Pin::set` drops `P` in place before switching variants.
                        unsafe { Pin::new_unchecked(this) }.set(Self::Consumed);
                        Poll::Ready(outcome)
                    }
                }
            }
            Self::Init { .. } | Self::Consumed => {
                Poll::Ready(Exit::Die(LibraryDefect::WorkflowConsumed.into()))
            }
        }
    }
}

/// Native control flow with caller-selected construction and scope storage.
pub fn async_workflow_with_storage<A, E, R, F>(
    storage: &crate::EffectConstruction<R, E>,
    scopes: &crate::PreparedScopePool<E>,
    factory: impl FnOnce(MacroContext<E, R>) -> F + Send + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    let factory = crate::internal::destruction::MetadataLock::new(Some(factory));
    reusable_macro_scoped_in(storage, scopes, move |context| {
        factory
            .lock()
            .take()
            .map_or(OnceWorkflow::Consumed, |factory| OnceWorkflow::Init {
                factory,
                context,
            })
    })
}

/// Adapt existing domain contexts to the same funded scoped lowering.
pub fn reusable_macro_scoped_in<A, E, R, F, P>(
    storage: &crate::EffectConstruction<R, E>,
    scopes: &crate::PreparedScopePool<E>,
    factory: F,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(MacroContext<E, R>) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    let selected = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    reusable_scoped_in(storage, scopes, move |context| {
        match context.into_macro(&selected).map(&factory) {
            Ok(pending) => ReadyOrPending::Pending(pending),
            Err(error) => ReadyOrPending::Refused {
                mapper: on_capacity,
                error,
            },
        }
    })
}

/// Native-control bridge whose scope and interpreter handoffs are caller-owned.
pub struct StoredMacroContext<E: Send + 'static, R: Send + Sync + 'static> {
    /// Environment made available to the operation.
    env: Arc<R>,
    /// Execution context retained across this operation.
    context: Context,
    /// Scope authority retained through this operation.
    scope: crate::PreparedScope<E>,
    /// Application error mapper for refused capacity admission.
    on_capacity: fn(crate::memory::MemoryError) -> E,
}
/// Checkpoint identifying the scoped cleanup boundary of a stored macro body.
pub struct StoredCheckpoint<E: Send + 'static> {
    /// Scope position or owned state retained for checkpoint release.
    checkpoint: crate::scope::prepared::ReservedCheckpoint<E>,
    /// Execution context retained across this operation.
    context: Context,
    /// Backing for terminal publication after the operation finishes.
    terminal: runtime::PreparedNestedReservation<(), E>,
}
// Fields are owned values or handles to independently stable storage. No field
// is structurally pinned or refers to this record's address, including when E
// itself is !Unpin; extracting this record never moves a pinned E.
impl<E: Send + 'static> Unpin for StoredCheckpoint<E> {}
impl<E: Send + 'static> StoredCheckpoint<E> {
    /// Release the retained ownership or start its cleanup.
    async fn release<A: Send + 'static>(self) -> Result<(), Exit<A, E>> {
        runtime::evaluate_composed_reserved(&self.context, self.terminal, |finish| {
            self.checkpoint.execute(finish)
        })
        .await
        .into_failure()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> StoredMacroContext<E, R> {
    /// Reuse this admitted owner for existing domain bindings, with explicit
    /// construction authority for their ordinary Scope interface.
    fn into_macro(
        self,
        storage: &crate::EffectConstruction<R, E>,
    ) -> Result<MacroContext<E, R>, crate::memory::MemoryError> {
        let scope = crate::effect_scope! {from_prepared;scope:self.scope,storage:storage,}?;
        Ok(MacroContext::with_scope(self.env, self.context, scope))
    }

    /// Attach the selected typed continuation while preserving the current ownership boundary.
    pub async fn bind<P: StoredAsyncBindable<E, R>, A: Send + 'static>(
        &self,
        program: P,
    ) -> Result<P::Value, Exit<A, E>> {
        let scope = match self.scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return Err(runtime::capacity_failure(self.on_capacity, error)),
        };
        let context = self
            .context
            .try_capture()
            .map_err(|error| runtime::capacity_failure(self.on_capacity, error))?;
        program
            .evaluate_stored(
                Arc::clone(&self.env),
                crate::NativeContext::from_context(context),
                scope,
                self.on_capacity,
            )
            .await
            .into_failure()
    }
    /// Record the current scope position for later ordered cleanup.
    pub fn checkpoint<A: Send + 'static>(&self) -> Result<StoredCheckpoint<E>, Exit<A, E>> {
        let reserve = || {
            let pool = self
                .context
                .frames()
                .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
            let terminal = runtime::PreparedNestedReservation::<(), E>::reserve(pool)?;
            let checkpoint = self.scope.reserve_checkpoint(pool)?;
            let context = self.context.try_protected()?;
            Ok(StoredCheckpoint {
                checkpoint,
                context,
                terminal,
            })
        };
        reserve().map_err(|error| runtime::capacity_failure(self.on_capacity, error))
    }
    /// Release ownership back to the selected cleanup boundary.
    pub async fn release<A: Send + 'static>(
        &self,
        checkpoint: StoredCheckpoint<E>,
    ) -> Result<(), Exit<A, E>> {
        checkpoint.release().await
    }
    /// Yield execution cooperatively through the selected runtime context.
    pub async fn cooperate<A: Send + 'static>(&self) -> Result<(), Exit<A, E>> {
        let mut yielded = false;
        poll_fn(|cx| {
            if self.context.cancelled() {
                return Poll::Ready(Err(Exit::Interrupted));
            }
            if yielded {
                Poll::Ready(Ok(()))
            } else {
                yielded = true;
                cx.waker().wake_by_ref();
                Poll::Pending
            }
        })
        .await
    }
}
/// Reusable scoped control flow. Scope admission precedes the user's factory.
pub fn reusable_scoped_in<A, E, R, F, P>(
    storage: &crate::EffectConstruction<R, E>,
    scopes: &crate::PreparedScopePool<E>,
    factory: F,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: Fn(StoredMacroContext<E, R>) -> P + Send + Sync + 'static,
{
    let mapper = storage.on_capacity;
    Effect::scoped_future_with_storage(storage, scopes, move |env, native, scope| {
        match native.into_admitted().map(|context| {
            factory(StoredMacroContext {
                env,
                context,
                scope,
                on_capacity: mapper,
            })
        }) {
            Ok(pending) => ReadyOrPending::Pending(pending),
            Err(error) => ReadyOrPending::Refused { mapper, error },
        }
    })
}

/// Sealing traits for bindings evaluated with explicitly stored frames.
mod stored_sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
}
/// Sealed bindings supported by regional asynchronous computation lowering.
pub trait StoredAsyncBindable<E: Send + 'static, R: Send + Sync + 'static>:
    stored_sealed::Sealed + Send
{
    /// Successful value produced by this computation.
    type Value: Send + 'static;
    /// Evaluate the selected computation with explicit construction storage and scope authority.
    fn evaluate_stored(
        self,
        environment: Arc<R>,
        native: crate::NativeContext,
        scope: crate::PreparedScope<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> impl Future<Output = Exit<Self::Value, E>> + Send;
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> stored_sealed::Sealed
    for ResourceBinding<T, E, R>
{
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    StoredAsyncBindable<E, R> for ResourceBinding<T, E, R>
{
    /// Success value produced by this description.
    type Value = ResourceValue<T>;
    /// Evaluate the operation using the selected stored context.
    async fn evaluate_stored(
        self,
        environment: Arc<R>,
        native: NativeContext,
        scope: crate::PreparedScope<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> Exit<Self::Value, E> {
        crate::scope::prepared::run_ordinary(self, scope, native, environment, on_capacity).await
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> stored_sealed::Sealed
    for Effect<A, E, R>
{
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StoredAsyncBindable<E, R>
    for Effect<A, E, R>
{
    /// Success value produced by this description.
    type Value = A;
    /// Evaluate the operation using the selected stored context.
    async fn evaluate_stored(
        self,
        environment: Arc<R>,
        native: crate::NativeContext,
        _scope: crate::PreparedScope<E>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> Exit<A, E> {
        let context = match native.into_admitted() {
            Ok(context) => context,
            Err(error) => return runtime::capacity_failure(on_capacity, error),
        };
        let Some(pool) = context.frames() else {
            return runtime::capacity_failure(
                on_capacity,
                crate::memory::MemoryError::MissingRuntimeStorage,
            );
        };
        let terminal = match runtime::PreparedNestedReservation::<A, E>::reserve(pool) {
            Ok(terminal) => terminal,
            Err(error) => return runtime::capacity_failure(on_capacity, error),
        };
        let execution = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return runtime::capacity_failure(on_capacity, error),
        };
        runtime::evaluate_composed_reserved(&context, terminal, |finish| {
            self.execute(environment, execution, finish)
        })
        .await
    }
}
impl<T, E, R, F, M> stored_sealed::Sealed for crate::PreparedResourceBinding<T, E, R, F, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    M: Send + Sync + 'static,
{
}
impl<T, E, R, F, M> StoredAsyncBindable<E, R> for crate::PreparedResourceBinding<T, E, R, F, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, crate::PrimaryOutcomeRef<'a, E>) -> crate::Release<E, R>
        + Send
        + Sync
        + 'static,
    M: Fn(crate::memory::MemoryError) -> E + Send + Sync + 'static,
{
    /// Success value produced by this description.
    type Value = crate::PreparedResourceValue<T>;
    /// Evaluate the operation using the selected stored context.
    async fn evaluate_stored(
        self,
        environment: Arc<R>,
        native: crate::NativeContext,
        scope: crate::PreparedScope<E>,
        _: fn(crate::memory::MemoryError) -> E,
    ) -> Exit<Self::Value, E> {
        self.run_in_context(scope, native, environment).await
    }
}
impl<T, E, R, F, P, M> stored_sealed::Sealed
    for crate::PreparedFutureResourceBinding<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    P: Send + 'static,
    M: Send + Sync + 'static,
{
}
impl<T, E, R, F, P, M> StoredAsyncBindable<E, R>
    for crate::PreparedFutureResourceBinding<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, crate::PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Fn(crate::memory::MemoryError) -> E + Send + Sync + 'static,
{
    /// Success value produced by this description.
    type Value = crate::PreparedResourceValue<T>;
    /// Evaluate the operation using the selected stored context.
    async fn evaluate_stored(
        self,
        environment: Arc<R>,
        native: crate::NativeContext,
        scope: crate::PreparedScope<E>,
        _: fn(crate::memory::MemoryError) -> E,
    ) -> Exit<Self::Value, E> {
        self.run_in_context(scope, native, environment).await
    }
}
