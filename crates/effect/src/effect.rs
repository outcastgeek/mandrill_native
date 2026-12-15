//! The lazy Effect program and its typed execution combinators.

use crate::LibraryDefect;
use crate::effect_map;
use crate::internal::destruction::FlatDrop;
use crate::internal::outcome;
use crate::internal::runtime::prepared_graph::{self, ResourceValue};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{Consume, InstrumentationReservation, Once};
use crate::internal::workflow::{self, Workflow};
use crate::memory::{FramePool, FrameReservation, MemoryError, SharedRuntimeFrame};
use crate::prepared_provider::{
    BlockingProvider, HasGraphRetirement, HasPreparedProvider, RetiringProviderWorkingSet,
};
use crate::{
    Cancellation, Defect, Exit, HasCancellation, PrimaryOutcomeRef, Release, ResourceBinding,
    RunDriver, RunObserver,
};
use futures_util::FutureExt;
use std::alloc::Layout;
use std::any::TypeId;
use std::cell::UnsafeCell;
use std::future::Future;
use std::marker::PhantomData;
use std::mem::MaybeUninit;
use std::ops::ControlFlow;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// Shared callback representation. Calling it uses Rust trait-object dispatch;
/// `A`, `E`, and `R` remain statically typed and the vtable is never stored.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type Operation<A, E, R> = Arc<dyn Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync>;

/// Invokes the synchronous callback paired with an erased regional recipe.
type ReservedInvoke<A, E, R> = fn(&SharedRuntimeFrame, &R) -> Result<A, E>;
/// Keeps the original recipe available when lowering cannot admit storage.
type RecipeLowering<D, A, E, R> = Result<D, (MemoryError, Effect<A, E, R>)>;
/// Pairs an admitted synchronous callback owner with its invocation thunk.
type ReservedRecipe<A, E, R> = (SharedRuntimeFrame, ReservedInvoke<A, E, R>);
/// Transparent admission result for the independently owned driver and observer.
type OwnedRunAdmission<A, E> = Result<(RunDriver<A, E>, RunObserver<A, E>), MemoryError>;
/// Starts a regional operation with its retained frame and completion continuation.
type RegionOperation<A, E, R> = fn(SharedRuntimeFrame, Arc<R>, Context, Finish<A, E>) -> Step;

/// Allows one claimant to take a capture out of shared regional storage.
struct OnceCapture<F> {
    /// Ownership-transfer flag set by the sole successful claimant.
    taken: AtomicBool,
    /// Capture initialized until the claimant or final destructor consumes it.
    value: UnsafeCell<MaybeUninit<F>>,
}
// SAFETY: one successful CAS transfers F to its sole caller. No shared borrow
// of F is ever exposed, so only Send is required for the transferred payload.
unsafe impl<F: Send> Sync for OnceCapture<F> {}
impl<F> OnceCapture<F> {
    /// Stores a capture with its claim flag initially clear.
    const fn new(value: F) -> Self {
        Self {
            taken: AtomicBool::new(false),
            value: UnsafeCell::new(MaybeUninit::new(value)),
        }
    }
    /// Transfers the capture to one caller using an atomic claim.
    fn take(&self) -> Option<F> {
        self.taken
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .ok()?;
        // SAFETY: this unique successful claimant owns the initialized F; no
        // later caller or final frame destructor can access it again.
        Some(unsafe { (*self.value.get()).assume_init_read() })
    }
}
impl<F> Drop for OnceCapture<F> {
    /// Destroys the capture if no caller took ownership.
    fn drop(&mut self) {
        if !*self.taken.get_mut() {
            // SAFETY: exclusive final frame destruction, with no successful
            // claimant, owns the still-initialized capture.
            unsafe {
                self.value.get_mut().assume_init_drop();
            }
        }
    }
}

/// Explicit recipe-construction authority selected from an environment.
///
/// The retained pool owns its backing independently of either construction R or execution R.
/// Capacity refusal is mapped by the caller's typed policy.
pub struct EffectConstruction<R, E> {
    /// Physical frame pool used for recipe and callback construction.
    pub(crate) recipes: FramePool<'static>,
    /// Typed mapping for refusal by the selected construction storage.
    pub(crate) on_capacity: fn(MemoryError) -> E,
    /// Records the intended environment without retaining an environment value.
    environment: PhantomData<fn(R)>,
}

/// Regional recipe that folds a source exit after admitting callback resources.
struct RegionExitRecipe<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, F, X, G> {
    /// Source whose outcome is passed to the fold.
    source: Effect<A, E, R>,
    /// Continuation invoked with the source exit and admitted resources.
    callback: F,
    /// Reserves the callback resources before the source runs.
    admission: G,
    /// Maps admission failure into the fold's error channel.
    on_capacity: fn(MemoryError) -> X,
}
/// Regional recipe for a native continuation callback.
struct RegionNativeRecipe<F, E> {
    /// Callback that receives the run context and completion continuation.
    callback: F,
    /// Maps preparation failure into the native operation's error channel.
    on_capacity: fn(MemoryError) -> E,
}
/// Regional recipe for a fallible native future.
struct RegionFutureRecipe<F, M, E> {
    /// Builds the future using the selected environment and cancellation source.
    factory: F,
    /// Converts the native future's error into the effect's failure channel.
    on_error: M,
    /// Maps physical preparation failure before the future starts.
    on_capacity: fn(MemoryError) -> E,
}
/// Regional recipe for a future with a prepared resource scope.
struct RegionScopedFutureRecipe<F, E: Send + 'static> {
    /// Builds a scoped future after scope and context admission.
    factory: F,
    /// Selected pool supplying the resource scope.
    scopes: crate::PreparedScopePool<E>,
    /// Maps scope or working-storage refusal into the effect's failure channel.
    on_capacity: fn(MemoryError) -> E,
}
/// Regional recipe for a future receiving the complete native context.
struct RegionContextFutureRecipe<F, E> {
    /// Builds the native future with its owned environment and context.
    factory: F,
    /// Maps failure to admit the native run record.
    on_capacity: fn(MemoryError) -> E,
}
/// Retains startup ownership and pins a context-aware native future.
struct RegionContextFutureRun<P, R, F, E> {
    /// Future initialized at its final address on the first poll.
    pending: Option<P>,
    /// Environment consumed when the pending future is created.
    environment: Option<Arc<R>>,
    /// Native context consumed when the pending future is created.
    context: Option<crate::NativeContext>,
    /// Ties erased recipe interpretation to its callback and error types.
    marker: PhantomData<fn(F) -> E>,
    /// Keeps the recipe alive until after the pending future is destroyed.
    owner: SharedRuntimeFrame,
}
impl<A, E, R, F, P> Future for RegionContextFutureRun<P, R, F, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
{
    /// Complete exit returned by the native future.
    type Output = Exit<A, E>;
    /// Lazily initializes and polls the pinned future, retiring it in place on completion.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        context: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        // SAFETY: only pending is pinned. It is initialized once at its final
        // address before projection; the remaining ownership fields may move.
        let this = unsafe { self.get_unchecked_mut() };
        if this.pending.is_none() {
            let (Some(environment), Some(native)) = (this.environment.take(), this.context.take())
            else {
                return std::task::Poll::Ready(Exit::Die(
                    LibraryDefect::MissingEffectRecipe.into(),
                ));
            };
            // SAFETY: the constructor pairs this exact immutable callback
            // record; its owner is destroyed after the native future field.
            let recipe = unsafe {
                this.owner
                    .pointer()
                    .cast::<RegionContextFutureRecipe<F, E>>()
                    .as_ref()
            };
            this.pending = Some((recipe.factory)(environment, native));
        }
        let Some(pending) = this.pending.as_mut() else {
            return std::task::Poll::Ready(Exit::Die(LibraryDefect::MissingEffectRecipe.into()));
        };
        // SAFETY: the initialized native future remains pinned until its
        // in-place field destruction, before callback-owner release.
        match unsafe { std::pin::Pin::new_unchecked(pending) }.poll(context) {
            std::task::Poll::Pending => std::task::Poll::Pending,
            std::task::Poll::Ready(outcome) => {
                // SAFETY: Option<P> is structurally pinned. Pin::set drops the
                // completed P in place before changing its discriminant.
                unsafe { std::pin::Pin::new_unchecked(&mut this.pending) }.set(None);
                std::task::Poll::Ready(outcome)
            }
        }
    }
}
/// Startup or active state for a region-scoped native future, overlapping init with polling.
#[allow(clippy::large_enum_variant)]
enum RegionScopedState<P, R, E: Send + 'static> {
    /// Startup inputs consumed on the first poll to construct `P`.
    Init {
        /// Environment transferred into the recipe factory on first poll.
        environment: Arc<R>,
        /// Execution context wrapped into `NativeContext` on first poll.
        context: Context,
        /// Admitted resource scope transferred into the recipe factory on first poll.
        scope: crate::PreparedScope<E>,
    },
    /// Active scoped future pinned in place until settlement.
    Pending(P),
    /// Terminal state after completion or initialization panic.
    Done,
}

/// Retains startup ownership and pins a region-scoped native future without a coroutine wrapper.
struct RegionScopedFutureRun<P, R, F, E: Send + 'static> {
    /// Startup state or pinned future; declared before `owner` so `P` drops before its recipe.
    state: RegionScopedState<P, R, E>,
    /// Ties erased recipe interpretation to its callback and error types.
    marker: PhantomData<fn(F) -> E>,
    /// Keeps the recipe alive until after the pending future is destroyed.
    owner: SharedRuntimeFrame,
}

impl<A, E, R, F, P> Future for RegionScopedFutureRun<P, R, F, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: Fn(Arc<R>, crate::NativeContext, crate::PreparedScope<E>) -> P + Send + Sync + 'static,
{
    /// Complete exit returned by the scoped native future.
    type Output = Exit<A, E>;

    /// Lazily initializes and polls the pinned scoped future, retiring it in place on completion.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        context: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        // SAFETY: only `Pending(P)` is structurally pinned; `Init` is consumed before
        // `Pending(P)` is placed at its final address and pinned.
        let this = unsafe { self.get_unchecked_mut() };
        if matches!(this.state, RegionScopedState::Init { .. }) {
            let RegionScopedState::Init {
                environment,
                context: body_context,
                scope,
            } = std::mem::replace(&mut this.state, RegionScopedState::Done)
            else {
                return std::task::Poll::Ready(Exit::Die(
                    LibraryDefect::MissingEffectRecipe.into(),
                ));
            };
            // SAFETY: the constructor pairs this exact immutable callback
            // record; its owner is destroyed after `state`.
            let recipe = unsafe {
                this.owner
                    .pointer()
                    .cast::<RegionScopedFutureRecipe<F, E>>()
                    .as_ref()
            };
            this.state = RegionScopedState::Pending((recipe.factory)(
                environment,
                crate::NativeContext::from_context(body_context),
                scope,
            ));
        }
        match &mut this.state {
            RegionScopedState::Pending(pending) => {
                // SAFETY: the initialized scoped future remains pinned until its
                // in-place destruction via `Pin::set(Done)`, before `owner` release.
                match unsafe { std::pin::Pin::new_unchecked(pending) }.poll(context) {
                    std::task::Poll::Pending => std::task::Poll::Pending,
                    std::task::Poll::Ready(outcome) => {
                        // SAFETY: `Pin::set` drops `P` in place before changing its discriminant.
                        unsafe { std::pin::Pin::new_unchecked(&mut this.state) }
                            .set(RegionScopedState::Done);
                        std::task::Poll::Ready(outcome)
                    }
                }
            }
            RegionScopedState::Init { .. } | RegionScopedState::Done => {
                std::task::Poll::Ready(Exit::Die(LibraryDefect::MissingEffectRecipe.into()))
            }
        }
    }
}

/// Retains a fallible native future and the recipe used to translate its result.
struct RegionFutureRun<P, R, F, M, E> {
    // Rust drops fields in declaration order. The native future is destroyed
    // in place before releasing its environment, cancellation or callback owner.
    /// Pending future dropped before its recipe backing is released.
    pending: Option<P>,
    /// Environment consumed at initial polling.
    environment: Option<Arc<R>>,
    /// Cancellation token consumed at initial polling.
    cancellation: Option<Cancellation>,
    /// Records the factory, error mapper, and failure types of the erased recipe.
    marker: PhantomData<fn(F, M) -> E>,
    /// Keeps the factory and error mapper live through completion.
    owner: SharedRuntimeFrame,
}
impl<A, X, E, R, F, M, P> Future for RegionFutureRun<P, R, F, M, E>
where
    A: Send + 'static,
    X: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Result<A, X>> + Send + 'static,
    F: Fn(Arc<R>, Cancellation) -> P + Send + Sync + 'static,
    M: Fn(X) -> E + Send + Sync + 'static,
{
    /// Exit after translating the native result.
    type Output = Exit<A, E>;
    /// Polls the pinned future and maps its error after in-place retirement.
    fn poll(
        self: std::pin::Pin<&mut Self>,
        context: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        // SAFETY: only pending is projected as pinned below. It is initialized
        // once before its first poll and never moved or replaced afterwards.
        let this = unsafe { self.get_unchecked_mut() };
        // SAFETY: the constructor pairs this exact immutable callback record;
        // owner remains live through native future destruction.
        let recipe = unsafe {
            this.owner
                .pointer()
                .cast::<RegionFutureRecipe<F, M, E>>()
                .as_ref()
        };
        if this.pending.is_none() {
            let (Some(environment), Some(cancellation)) =
                (this.environment.take(), this.cancellation.take())
            else {
                return std::task::Poll::Ready(Exit::Die(
                    LibraryDefect::MissingEffectRecipe.into(),
                ));
            };
            this.pending = Some((recipe.factory)(environment, cancellation));
        }
        let Some(pending) = this.pending.as_mut() else {
            return std::task::Poll::Ready(Exit::Die(LibraryDefect::MissingEffectRecipe.into()));
        };
        // SAFETY: pending was placed at its final address in this pinned frame.
        let outcome = match unsafe { std::pin::Pin::new_unchecked(pending) }.poll(context) {
            std::task::Poll::Pending => return std::task::Poll::Pending,
            std::task::Poll::Ready(outcome) => outcome,
        };
        // SAFETY: the pinned Option drops P in place before result mapping or
        // publication. The callback owner remains live through that destructor.
        unsafe { std::pin::Pin::new_unchecked(&mut this.pending) }.set(None);
        std::task::Poll::Ready(match outcome {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail((recipe.on_error)(error)),
        })
    }
}
/// Prepared startup record for one native operation.
struct RegionNativeStart<A: Send + 'static, E: Send + 'static, R> {
    /// Retained recipe backing passed to the native operation.
    owner: SharedRuntimeFrame,
    /// Environment selected for this execution.
    environment: Arc<R>,
    /// Context used for the operation's cancellation check.
    context: Context,
    /// Terminal continuation receiving interruption or the operation's outcome.
    finish: Finish<A, E>,
    /// Thunk paired with the concrete recipe in the retained frame.
    call: RegionOperation<A, E, R>,
}
impl<A, E, R> Consume<(), Step> for RegionNativeStart<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Checks cancellation before entering the native recipe.
    fn consume(self, (): ()) -> Step {
        if !runtime::begin_operation(&self.context) {
            return self.finish.call(Exit::Interrupted).unwrap_or(Step::Done);
        }
        (self.call)(self.owner, self.environment, self.context, self.finish)
    }
}
impl<R, E> EffectConstruction<R, E> {
    /// Retain caller-selected construction storage without requiring an R value
    /// before startup. The type parameter records the intended environment;
    /// every recipe still consumes this exact pool's physical capacity.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe-pool ownership refusal before constructing
    /// the retained construction capability.
    pub fn from_pool(
        recipes: &FramePool<'static>,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            recipes: recipes.try_clone()?,
            on_capacity,
            environment: PhantomData,
        })
    }
    /// Map a refusal through this explicit capability's existing typed policy.
    #[must_use]
    pub fn capacity_error(&self, error: MemoryError) -> E {
        (self.on_capacity)(error)
    }
    /// Expose the configured refusal-mapping function pointer for internal prepared recipes.
    pub(crate) const fn on_capacity_fn(&self) -> fn(MemoryError) -> E {
        self.on_capacity
    }
    /// Capture one immutable callback/value in this descriptor's selected recipe
    /// storage. Refusal returns before initialization, without alternate backing.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe-frame reservation refusal before installing
    /// the captured value.
    pub fn capture<T: Send + Sync + 'static>(
        &self,
        value: T,
    ) -> Result<crate::memory::SharedFrameValue<T>, MemoryError> {
        Ok(self.recipes.reserve::<T>()?.initialize_shared(value))
    }

    ///
    /// # Errors
    ///
    /// Returns the ownership refusal from retaining the pool chosen by `select`.
    /// The selector runs once; no effect body is executed.
    pub fn from_environment(
        environment: &R,
        select: impl FnOnce(&R) -> &FramePool<'static>,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Self, MemoryError> {
        Self::from_pool(select(environment), on_capacity)
    }
    ///
    /// # Errors
    ///
    /// Returns the selected regional ownership refusal. The original handle
    /// and its stored recipe or value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            recipes: self.recipes.try_clone()?,
            on_capacity: self.on_capacity,
            environment: PhantomData,
        })
    }

    /// Retain the same construction pool with a capacity policy for a
    /// different application error channel.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe-pool ownership refusal. No replacement pool
    /// is allocated for the new capacity policy.
    pub fn with_capacity<X>(
        &self,
        on_capacity: fn(MemoryError) -> X,
    ) -> Result<EffectConstruction<R, X>, MemoryError> {
        crate::effect! { construction; pool: &self.recipes, on_capacity: on_capacity, }
    }

    /// Build a recipe for an outer environment using this same pool and capacity policy.
    /// If retaining the pool fails, the returned recipe reports the refusal at execution.
    pub fn build_for_environment<A, Outer>(
        &self,
        build: impl FnOnce(&EffectConstruction<Outer, E>) -> Effect<A, E, Outer>,
    ) -> Effect<A, E, Outer>
    where
        A: Send + 'static,
        E: Send + 'static,
        Outer: Send + Sync + 'static,
    {
        match crate::effect! { construction; pool: &self.recipes, on_capacity: self.on_capacity, } {
            Ok(storage) => build(&storage),
            Err(error) => Effect::capacity_refused(error, self.on_capacity),
        }
    }

    /// Retain this construction authority as an ordinary typed step. This
    /// permits checked per-invocation captures in reusable computation blocks.
    pub fn retain_effect(&self) -> Effect<Self, E, R>
    where
        R: Send + Sync + 'static,
        E: Send + 'static,
    {
        let retained = match self.try_clone() {
            Ok(retained) => retained,
            Err(error) => return Effect::construction_refused(self, error),
        };
        Effect::try_sync_with_storage(self, move || retained.try_clone(), self.on_capacity)
    }
}

/// Completion that updates a parent after protected work.
struct ProtectedFinish<A: Send + 'static, E: Send + 'static> {
    /// Parent context recording any protected failure.
    parent: Context,
    /// Continuation receiving the unmodified outcome.
    finish: Finish<A, E>,
}
impl<A: Send + 'static, E: Send + 'static> Consume<Exit<A, E>, Step> for ProtectedFinish<A, E> {
    /// Records protected failure before publishing the exit.
    fn consume(self, outcome: Exit<A, E>) -> Step {
        self.parent.record_protected_failure(&outcome);
        self.finish.call(outcome).unwrap_or(Step::Done)
    }
}

/// Regional composition record retaining the source and its success callback.
struct RegionComposition<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, F> {
    /// Source evaluated before applying the callback.
    source: Effect<A, E, R>,
    /// Mapping or flat-mapping callback for a successful source value.
    callback: F,
    /// Maps refusal to reserve continuation storage.
    on_capacity: fn(MemoryError) -> E,
}

/// Applies a success transformation according to whether it produces another effect.
trait RegionCompose<
    A,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    const FLAT: bool,
>
{
    /// Transforms the value and continues execution with the selected environment.
    fn compose(
        &self,
        value: A,
        environment: Arc<R>,
        context: Context,
        finish: Finish<B, E>,
    ) -> Step;
}

impl<A, B, E, R, F> RegionCompose<A, B, E, R, false> for F
where
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(A) -> B,
{
    /// Maps a success value and captures any callback panic as a defect.
    fn compose(&self, value: A, _: Arc<R>, _: Context, finish: Finish<B, E>) -> Step {
        let outcome = catch_unwind(AssertUnwindSafe(|| self(value)))
            .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Success);
        finish.call(outcome).unwrap_or(Step::Done)
    }
}

impl<A, B, E, R, F> RegionCompose<A, B, E, R, true> for F
where
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(A) -> Effect<B, E, R>,
{
    /// Constructs the next effect and runs it in the inherited context.
    fn compose(
        &self,
        value: A,
        environment: Arc<R>,
        context: Context,
        finish: Finish<B, E>,
    ) -> Step {
        match catch_unwind(AssertUnwindSafe(|| self(value))) {
            Ok(next) => next.execute(environment, context, finish),
            Err(panic) => finish
                .call(Exit::Die(Defect::from_panic(panic)))
                .unwrap_or(Step::Done),
        }
    }
}

/// Retained continuation that applies a regional success transformation.
struct RegionComposeNext<A, B: Send + 'static, E: Send + 'static, R, F, const FLAT: bool> {
    /// Owns the exact composition recipe for the callback.
    owner: SharedRuntimeFrame,
    /// Environment used by the transformation or its resulting effect.
    environment: Arc<R>,
    /// Captured context used for cancellation and successor execution.
    context: Context,
    /// Continuation for the full composed outcome.
    finish: Finish<B, E>,
    /// Identifies the source and callback types erased by the frame owner.
    marker: PhantomData<fn(A, F)>,
}

impl<A, B, E, R, F, const FLAT: bool> Consume<Exit<A, E>, Step>
    for RegionComposeNext<A, B, E, R, F, FLAT>
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: RegionCompose<A, B, E, R, FLAT> + Send + Sync + 'static,
{
    /// Forwards failures or cancellation and runs the callback only for an active success.
    fn consume(self, outcome: Exit<A, E>) -> Step {
        match outcome.into_failure() {
            Err(failure) => self.finish.call(failure).unwrap_or(Step::Done),
            Ok(_) if self.context.cancelled() => {
                self.finish.call(Exit::Interrupted).unwrap_or(Step::Done)
            }
            Ok(value) => {
                // SAFETY: the paired constructor initialized this exact immutable
                // composite; this continuation retains its counted frame owner.
                let recipe = unsafe {
                    self.owner
                        .pointer()
                        .cast::<RegionComposition<A, E, R, F>>()
                        .as_ref()
                };
                recipe
                    .callback
                    .compose(value, self.environment, self.context, self.finish)
            }
        }
    }
}

/// Admitted startup record for a regional composition.
struct RegionComposeStart<
    A,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F,
    const FLAT: bool,
> {
    /// Retained frame holding the source and transformation.
    owner: SharedRuntimeFrame,
    /// Environment for the source and successor.
    environment: Arc<R>,
    /// Context used for startup and successor capture.
    context: Context,
    /// Continuation completed by the composed recipe.
    finish: Finish<B, E>,
    /// Reserved frame for the source's next continuation.
    next: FrameReservation<'static, RegionComposeNext<A, B, E, R, F, FLAT>>,
}

impl<A, B, E, R, F, const FLAT: bool> Consume<(), Step> for RegionComposeStart<A, B, E, R, F, FLAT>
where
    A: Send + 'static,
    B: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: RegionCompose<A, B, E, R, FLAT> + Send + Sync + 'static,
{
    /// Checks startup, captures successor context, and starts the source.
    fn consume(self, (): ()) -> Step {
        if !runtime::begin_operation(&self.context) {
            return self.finish.call(Exit::Interrupted).unwrap_or(Step::Done);
        }
        // SAFETY: only the constructor's matching operation thunk creates this
        // start record; its owner retains the exact initialized composite.
        let recipe = unsafe {
            self.owner
                .pointer()
                .cast::<RegionComposition<A, E, R, F>>()
                .as_ref()
        };
        let next_context = match self.context.try_capture() {
            Ok(context) => context,
            Err(error) => {
                return self
                    .finish
                    .call(runtime::capacity_failure(recipe.on_capacity, error))
                    .unwrap_or(Step::Done);
            }
        };
        let source = recipe.source.clone();
        let next = Once::prepared(
            self.next,
            RegionComposeNext {
                owner: self.owner,
                environment: Arc::clone(&self.environment),
                context: next_context,
                finish: self.finish,
                marker: PhantomData,
            },
        );
        source.execute(self.environment, self.context, next)
    }
}

/// Work to run after admitting a synchronous operation's continuations.
enum ReservedSyncAction<A, E, R> {
    /// Invokes the callback stored in the retained recipe frame.
    Invoke(
        /** Shared frame owning the installed callback. */ SharedRuntimeFrame,
        /** Thunk matched to the installed callback type. */ ReservedInvoke<A, E, R>,
    ),
}

/// Stores a synchronous result until the reserved completion step executes.
struct ReservedSyncCompletion<A: Send + 'static, E: Send + 'static> {
    /// Outcome obtained by executing or interrupting the callback.
    outcome: Exit<A, E>,
    /// Destination for the stored outcome.
    finish: Finish<A, E>,
}

impl<A: Send + 'static, E: Send + 'static> Consume<(), Step> for ReservedSyncCompletion<A, E> {
    /// Transfers the stored exit to the caller's completion.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}

/// Admitted run record for a regional synchronous callback.
struct ReservedSyncRun<A: Send + 'static, E: Send + 'static, R> {
    /// Native work selected for this callback invocation.
    action: ReservedSyncAction<A, E, R>,
    /// Environment borrowed by the synchronous callback.
    environment: Arc<R>,
    /// Context consulted before entering the callback.
    context: Context,
    /// Continuation transferred into the completion record.
    finish: Finish<A, E>,
    /// Frame reserved before the callback for its completion record.
    completion: FrameReservation<'static, ReservedSyncCompletion<A, E>>,
}

impl<A, E, R> Consume<(), Step> for ReservedSyncRun<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Runs the callback or records interruption, then installs the completion step.
    fn consume(self, (): ()) -> Step {
        let outcome = if runtime::begin_operation(&self.context) {
            catch_unwind(AssertUnwindSafe(|| match self.action {
                ReservedSyncAction::Invoke(owner, invoke) => {
                    match invoke(&owner, &self.environment) {
                        Ok(value) => Exit::Success(value),
                        Err(error) => Exit::Fail(error),
                    }
                }
            }))
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
        } else {
            Exit::Interrupted
        };
        Step::More(Once::prepared(
            self.completion,
            ReservedSyncCompletion {
                outcome,
                finish: self.finish,
            },
        ))
    }
}

/// Parts needed to bind an admitted synchronous source to a new callback.
struct ReservedSyncBind<A, E, R, F, X> {
    /// Retained source frame and its invocation thunk.
    left: (SharedRuntimeFrame, ReservedInvoke<A, E, R>),
    /// Selects the callback storage from the run environment.
    callback_pool: fn(&R) -> &FramePool<'static>,
    /// Builds the bound callback from the source value.
    factory: F,
    /// Maps the source's expected error into the combined error type.
    map_error: fn(E) -> X,
    /// Maps refusal of the selected regional storage.
    on_capacity: fn(MemoryError) -> X,
}

/// Prepared parts for scheduling a callback after a synchronous gate succeeds.
struct ReservedScheduledBind<A, E, R, F> {
    /// Retained gate frame and its invocation thunk.
    gate: (SharedRuntimeFrame, ReservedInvoke<A, E, R>),
    /// Selects regional storage for the scheduled callback.
    callback_pool: fn(&R) -> &FramePool<'static>,
    /// Builds the scheduled future from the gate value.
    factory: F,
    /// Maps storage refusal into the scheduled error channel.
    on_capacity: fn(MemoryError) -> E,
}

/// One-shot prepared graph descriptor retained in a recipe frame.
struct PreparedGraphRecipe<D, E> {
    /// Descriptor slot taken by the first successful execution.
    graph: Mutex<Option<D>>,
    /// Constructs the error used after the descriptor was consumed.
    on_consumed: fn() -> E,
}

/// Frame owner paired with a checked graph descriptor type.
struct CheckedPreparedGraph<D> {
    /// Maintains ownership of the erased descriptor frame.
    owner: SharedRuntimeFrame,
    /// Carries the validated descriptor type across graph lowering.
    descriptor: PhantomData<fn(D) -> D>,
}

/// Prepared graph followed by a synchronous, region-backed callback.
struct PreparedGraphSyncBind<D, R, E, F> {
    /// Retained typed predecessor description.
    predecessor: CheckedPreparedGraph<D>,
    /// Selects the successor callback frame pool.
    callback_pool: fn(&R) -> &FramePool<'static>,
    /// Builds the callback using the predecessor's success value.
    factory: F,
    /// Maps failure to admit successor storage.
    on_capacity: fn(MemoryError) -> E,
}

/// Prepared graph followed by a second prepared graph.
struct PreparedGraphThen<D, R, E, F> {
    /// Retained typed predecessor description.
    predecessor: CheckedPreparedGraph<D>,
    /// Selects regional storage for the successor description.
    successor_pool: fn(&R) -> &FramePool<'static>,
    /// Builds the successor from the predecessor's success value.
    factory: F,
    /// Maps refusal to admit the successor.
    on_capacity: fn(MemoryError) -> E,
    /// Constructs the expected error if the successor has already been taken.
    on_consumed: fn() -> E,
}

// Only the unsafe literal retiring constructor seals these inputs.
/// Seals the prepared blocking bind used with retiring worker authority.
struct RetiringBlockingBind<D, R, E, F>(
    /** Sealed regional predecessor and retiring callback inputs. */
    PreparedGraphSyncBind<D, R, E, F>,
);

/// One native read operation on a resource-scoped reader state.
struct PreparedReadStep<S: Send + 'static, E> {
    /// Scoped cell from which the reader state is temporarily taken.
    reader: ResourceValue<Mutex<Option<S>>>,
    /// Native read step invoked with exclusive access to the state.
    step: fn(&mut S) -> Exit<(), E>,
}

impl<S: Send + 'static, E> PreparedReadStep<S, E> {
    /// Takes the reader for native work and restores it without holding the mutex across I/O.
    fn run(&self) -> Exit<(), E> {
        let mut state = match self.reader.with(|slot| lock_read_state(slot).take()) {
            Ok(Some(state)) => state,
            Ok(None) => return Exit::Die(LibraryDefect::ResourceScopeEnded.into()),
            Err(defect) => return Exit::Die(defect),
        };
        // Neither the state mutex nor the resource publication lock spans I/O.
        let outcome = (self.step)(&mut state);
        match self
            .reader
            .with(move |slot| *lock_read_state(slot) = Some(state))
        {
            Ok(()) => outcome,
            Err(defect) => Exit::Die(defect),
        }
    }
}

/// Locks reader metadata, recovering the state after mutex poisoning.
fn lock_read_state<S>(slot: &Mutex<Option<S>>) -> std::sync::MutexGuard<'_, Option<S>> {
    slot.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Storage and execution strategy of a lazy operation description.
enum Recipe<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Runs an ordinary callback with flat retirement.
    Ordinary(/** Shared closure retained by flat drop. */ FlatDrop<Operation<A, E, R>>),
    /// Runs a preallocated synchronous callback.
    Reserved {
        /// Retains the exact frame holding the callback.
        owner: SharedRuntimeFrame,
        /// Invokes the callback type installed in the frame.
        invoke: ReservedInvoke<A, E, R>,
        /// Maps preparation refusal for synchronous execution.
        on_capacity: fn(MemoryError) -> E,
    },
    /// Runs an erased prepared graph descriptor.
    PreparedGraph {
        /// Retains the one-shot graph descriptor.
        owner: SharedRuntimeFrame,
        /// Identifies the concrete descriptor for checked lowering.
        payload_type: TypeId,
        /// Maps refusal to admit the graph's execution.
        on_capacity: fn(MemoryError) -> E,
    },
    /// Runs a native region-backed continuation.
    RegionOperation {
        /// Retains the immutable native recipe frame.
        owner: SharedRuntimeFrame,
        /// Starts the native operation paired with the frame.
        invoke: RegionOperation<A, E, R>,
        /// Maps capacity failures before the native operation starts.
        on_capacity: fn(MemoryError) -> E,
        /// Known maximum retained cleanup failures, when available.
        cleanup_bound: Option<usize>,
    },
    /// Retains a typed preparation failure as a lazy recipe.
    Refused {
        /// Original physical admission or storage error.
        error: MemoryError,
        /// Converts the stored error into the effect's expected failure.
        on_capacity: fn(MemoryError) -> E,
    },
}

/// Borrows and invokes the exact synchronous callback installed in the erased frame.
fn reserved_sync_invoke<A, E, R, F>(owner: &SharedRuntimeFrame, env: &R) -> Result<A, E>
where
    F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
{
    // SAFETY: install_sync_recipe initializes the typed reservation with
    // exactly F and pairs it with this thunk. The shared owner keeps F live
    // and immutable for the entire call, including concurrent invocations.
    let callback = unsafe { owner.pointer().cast::<F>().as_ref() };
    callback(env)
}

/// An opaque, lazy recipe.
///
/// Cloning never clones a running future. If an allocator-backed recipe's owner count is
/// exhausted, the clone is a typed capacity failure rather than a copy of the original recipe.
/// This also applies to clones performed inside combinators and execution entry points. Use
/// [`Self::try_clone_recipe`] to observe refusal before execution.
#[must_use = "an Effect is a description; call run to execute it"]
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static = ()`.
pub struct Effect<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static = ()> {
    /// Storage and execution strategy for this lazy recipe.
    operation: Recipe<A, E, R>,
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone for Effect<A, E, R> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        match &self.operation {
            Recipe::Ordinary(operation) => Self {
                operation: Recipe::Ordinary(operation.clone()),
            },
            Recipe::Reserved { on_capacity, .. }
            | Recipe::PreparedGraph { on_capacity, .. }
            | Recipe::RegionOperation { on_capacity, .. }
            | Recipe::Refused { on_capacity, .. } => {
                self.try_clone_recipe().unwrap_or_else(|error| Self {
                    operation: Recipe::Refused {
                        error,
                        on_capacity: *on_capacity,
                    },
                })
            }
        }
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Effect<A, E, R> {
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `operation` (`impl Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static`): Typed operation definition or callback selected for execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(
        operation: impl Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    ) -> Self {
        Self {
            operation: Recipe::Ordinary(FlatDrop::new(Arc::new(operation))),
        }
    }

    /// Installs a native continuation in caller-selected construction storage.
    pub(crate) fn new_in<F>(storage: &EffectConstruction<R, E>, callback: F) -> Self
    where
        F: Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    {
        Self::new_in_build(storage, || callback)
    }

    /// Reserves native recipe storage before invoking the construction callback.
    fn new_in_build<F>(storage: &EffectConstruction<R, E>, build: impl FnOnce() -> F) -> Self
    where
        F: Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    {
        let reservation = match storage.recipes.reserve::<RegionNativeRecipe<F, E>>() {
            Ok(frame) => frame,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Self {
            operation: Recipe::RegionOperation {
                owner: reservation.share(RegionNativeRecipe {
                    callback: build(),
                    on_capacity: storage.on_capacity,
                }),
                invoke: Self::execute_native::<F>,
                on_capacity: storage.on_capacity,
                cleanup_bound: None,
            },
        }
    }

    /// Starts a retained native callback with its selected capacity policy.
    fn execute_native<F>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        F: Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    {
        // SAFETY: new_in initializes this exact immutable recipe before exposing
        // the paired thunk; owner retains that allocation for this access.
        let on_capacity =
            unsafe { owner.pointer().cast::<RegionNativeRecipe<F, E>>().as_ref() }.on_capacity;
        Self::prepare_native(
            owner,
            environment,
            context,
            finish,
            on_capacity,
            Self::call_native::<F>,
        )
    }
    /// Invokes the concrete native closure borrowed from its retained frame.
    fn call_native<F>(
        owner: impl std::borrow::Borrow<SharedRuntimeFrame>,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        F: Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    {
        let owner: &SharedRuntimeFrame = std::borrow::Borrow::borrow(&owner);
        // SAFETY: this thunk is paired only with new_in's exact payload, and
        // owner remains live until the callback has returned.
        let recipe = unsafe { owner.pointer().cast::<RegionNativeRecipe<F, E>>().as_ref() };
        (recipe.callback)(environment, context, finish)
    }
    /// Admits startup work before invoking a retained regional operation.
    fn prepare_native(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
        on_capacity: fn(MemoryError) -> E,
        call: RegionOperation<A, E, R>,
    ) -> Step {
        let refuse = |finish: Finish<A, E>, error| {
            finish
                .call(runtime::capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done)
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        let start = match pool.reserve() {
            Ok(frame) => frame,
            Err(error) => return refuse(finish, error),
        };
        let instrumentation = match InstrumentationReservation::reserve(pool) {
            Ok(reservation) => reservation,
            Err(error) => return refuse(finish, error),
        };
        let captures =
            (|| Ok::<_, MemoryError>((context.try_capture()?, context.try_capture()?)))();
        let (restore_context, operation_context) = match captures {
            Ok(captures) => captures,
            Err(error) => return refuse(finish, error),
        };
        let (finish, tag) = instrumentation.finish(finish, restore_context);
        let step = Step::More(Once::prepared(
            start,
            RegionNativeStart::<A, E, R> {
                owner,
                environment,
                context: operation_context,
                finish,
                call,
            },
        ));
        runtime::instrument_step_reserved(step, context, tag)
    }

    /// Layout of the exact synchronous recipe produced by `factory`. This
    /// does not call the factory; use it to size the caller's recipe pool.
    #[must_use]
    pub const fn sync_recipe_layout<F>(_: &impl FnOnce() -> F) -> Layout
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        Layout::new::<F>()
    }

    /// Construct a reusable synchronous recipe in a frame selected from the
    /// construction environment. Refusal does not call `factory` or allocate
    /// a replacement recipe. The completed recipe owns its backing separately
    /// from the environment used for execution.
    ///
    /// Ordinary execution requires [`Self::run_with_frames`] with matching
    /// work and cleanup pools. It reserves its transitions before invoking the
    /// callback and maps reservation failure through `on_capacity`.
    /// Alternatively, use [`Self::into_prepared_sync`] or
    /// [`Self::into_prepared_blocking`] and admit the prepared graph to
    /// provision run and continuation backing. If `Clone` cannot retain a
    /// reserved owner, the clone is a recipe that fails through `on_capacity`.
    /// Use `try_clone_recipe` to handle that refusal before running.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe-frame reservation refusal before invoking
    /// the callback factory.
    pub fn try_sync_in<F>(
        environment: &R,
        pool: impl FnOnce(&R) -> &FramePool<'static>,
        factory: impl FnOnce() -> F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        let reservation = pool(environment).reserve::<F>()?;
        Ok(Self::install_sync_recipe(
            reservation,
            factory(),
            on_capacity,
        ))
    }

    /// Maximum concrete work-frame layout for ordinary execution of a
    /// region-backed synchronous recipe. Each active leaf holds six frames:
    /// entry, completion, and four context entry/restore controls. Caller
    /// continuations and root state have their own storage requirements.
    ///
    /// # Errors
    ///
    /// Returns invalid layout or instrumentation layout-demand failure if the
    /// combined synchronous execution frame cannot be represented.
    pub fn sync_execution_layout() -> Result<Layout, MemoryError> {
        let contextual = InstrumentationReservation::<A, E>::layouts().maximum_layout()?;
        let layouts = [
            Layout::new::<ReservedSyncRun<A, E, R>>(),
            Layout::new::<ReservedSyncCompletion<A, E>>(),
            contextual,
            runtime::ParallelContextReservation::layout(),
            runtime::PreparedNestedReservation::<A, E>::layouts().0,
            runtime::PreparedNestedReservation::<A, E>::layouts().1,
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or_default();
        let alignment = layouts.iter().map(Layout::align).max().unwrap_or(1);
        Layout::from_size_align(size, alignment)
            .map(|layout| layout.pad_to_align())
            .map_err(|_| MemoryError::InvalidLayout)
    }

    /// Admits startup and completion steps before invoking a synchronous callback.
    fn execute_reserved_sync(
        action: ReservedSyncAction<A, E, R>,
        on_capacity: fn(MemoryError) -> E,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step {
        let refuse = |finish: Finish<A, E>, error| {
            let outcome = catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            // The caller already owns this continuation. In particular, a
            // failed admission must not allocate a new trampoline closure.
            finish.call(outcome).unwrap_or(Step::Done)
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        let completion = match pool.reserve() {
            Ok(reservation) => reservation,
            Err(error) => return refuse(finish, error),
        };
        let instrumentation = match InstrumentationReservation::reserve(pool) {
            Ok(reservation) => reservation,
            Err(error) => return refuse(finish, error),
        };
        let operation = match pool.reserve() {
            Ok(reservation) => reservation,
            Err(error) => return refuse(finish, error),
        };
        let captures =
            (|| Ok::<_, MemoryError>((context.try_capture()?, context.try_capture()?)))();
        let (restore_context, operation_context) = match captures {
            Ok(captures) => captures,
            Err(error) => return refuse(finish, error),
        };
        let (finish, tag) = instrumentation.finish(finish, restore_context);
        let step = Step::More(Once::prepared(
            operation,
            ReservedSyncRun {
                action,
                environment,
                context: operation_context,
                finish,
                completion,
            },
        ));
        runtime::instrument_step_reserved(step, context, tag)
    }

    /// Installs a typed synchronous callback into its admitted regional frame.
    fn install_sync_recipe<F>(
        reservation: FrameReservation<'static, F>,
        callback: F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Self
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        Self {
            operation: Recipe::Reserved {
                owner: reservation.share(callback),
                invoke: reserved_sync_invoke::<A, E, R, F>,
                on_capacity,
            },
        }
    }

    /// Compose in caller-selected construction storage. Admission refusal
    /// returns the original source without invoking the callback factory.
    /// Ordinary execution requires caller-supplied run frames.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the composition reservation refusal together with the original
    /// source effect, without invoking the callback factory.
    pub fn try_map_in<B, F>(
        self,
        environment: &R,
        pool: impl FnOnce(&R) -> &FramePool<'static>,
        factory: impl FnOnce() -> F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        F: Fn(A) -> B + Send + Sync + 'static,
    {
        self.try_compose_in::<B, F, false>(environment, pool, factory, on_capacity)
    }

    /// Construct a dependent ordinary Effect composition in caller-selected
    /// storage. The dependent factory runs only after source success; returned
    /// Effects keep their own construction and execution storage contracts.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the composition reservation refusal together with the original
    /// source effect, without invoking the callback factory.
    pub fn try_flat_map_in<B, F>(
        self,
        environment: &R,
        pool: impl FnOnce(&R) -> &FramePool<'static>,
        factory: impl FnOnce() -> F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        F: Fn(A) -> Effect<B, E, R> + Send + Sync + 'static,
    {
        self.try_compose_in::<B, F, true>(environment, pool, factory, on_capacity)
    }

    #[allow(clippy::result_large_err)]
    /// Selects the environment's frame pool for a regional composition.
    fn try_compose_in<B, F, const FLAT: bool>(
        self,
        environment: &R,
        pool: impl FnOnce(&R) -> &FramePool<'static>,
        factory: impl FnOnce() -> F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        F: RegionCompose<A, B, E, R, FLAT> + Send + Sync + 'static,
    {
        self.try_compose_pool::<B, F, FLAT>(pool(environment), factory, on_capacity)
    }
    #[allow(clippy::result_large_err)]
    /// Builds a regional composition, returning the original source on admission refusal.
    fn try_compose_pool<B, F, const FLAT: bool>(
        self,
        pool: &FramePool<'static>,
        factory: impl FnOnce() -> F,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        F: RegionCompose<A, B, E, R, FLAT> + Send + Sync + 'static,
    {
        let cleanup_bound = if FLAT { None } else { self.cleanup_bound() };
        let reservation = match pool.reserve::<RegionComposition<A, E, R, F>>() {
            Ok(reservation) => reservation,
            Err(error) => return Err((error, self)),
        };
        Ok(Effect {
            operation: Recipe::RegionOperation {
                owner: reservation.share(RegionComposition {
                    source: self,
                    callback: factory(),
                    on_capacity,
                }),
                invoke: Self::execute_composition::<B, F, FLAT>,
                on_capacity,
                cleanup_bound,
            },
        })
    }

    /// Reusable synchronous construction with explicit caller storage.
    pub fn sync_with_storage<F>(storage: &EffectConstruction<R, E>, callback: F) -> Self
    where
        F: Fn() -> A + Send + Sync + 'static,
    {
        /// Invokes the installed synchronous success callback through its exact frame type.
        fn invoke<A, R, F: Fn() -> A>(owner: &SharedRuntimeFrame, _: &R) -> A {
            // SAFETY: the constructor stores exactly F in this shared frame.
            let callback = unsafe { owner.pointer().cast::<F>().as_ref() };
            callback()
        }
        let frame = match storage.recipes.reserve::<F>() {
            Ok(frame) => frame,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Self {
            operation: Recipe::Reserved {
                owner: frame.share(callback),
                invoke: |owner, environment| Ok(invoke::<A, R, F>(owner, environment)),
                on_capacity: storage.on_capacity,
            },
        }
    }
    /// Build a reusable synchronous callback, mapping its typed error into `E`.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn try_sync_with_storage<X>(
        storage: &EffectConstruction<R, E>,
        callback: impl Fn() -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        Self::new_in(storage, move |_, _, finish| {
            let outcome = catch_unwind(AssertUnwindSafe(|| match callback() {
                Ok(value) => Exit::Success(value),
                Err(error) => Exit::Fail(on_error(error)),
            }))
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            finish.call(outcome).unwrap_or(Step::Done)
        })
        .with_cleanup_bound(Some(0))
    }
    /// Build a synchronous callback and error mapper consumed by one execution.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn try_sync_once_with_storage<X, F, M>(
        storage: &EffectConstruction<R, E>,
        callback: F,
        on_error: M,
    ) -> Self
    where
        F: FnOnce() -> Result<A, X> + Send + 'static,
        M: FnOnce(X) -> E + Send + 'static,
    {
        Self::try_sync_once_build_with_storage(storage, || (callback, on_error))
    }

    /// Admits storage before building an affine synchronous callback and error mapper.
    pub(crate) fn try_sync_once_build_with_storage<X, F, M>(
        storage: &EffectConstruction<R, E>,
        build: impl FnOnce() -> (F, M),
    ) -> Self
    where
        F: FnOnce() -> Result<A, X> + Send + 'static,
        M: FnOnce(X) -> E + Send + 'static,
    {
        Self::new_in_build(storage, || {
            let capture = OnceCapture::new(build());
            move |_, _, finish| {
                let outcome = match capture.take() {
                    Some((callback, on_error)) => {
                        catch_unwind(AssertUnwindSafe(|| match callback() {
                            Ok(value) => Exit::Success(value),
                            Err(error) => Exit::Fail(on_error(error)),
                        }))
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
                    }
                    None => Exit::Die(LibraryDefect::SyncCallbackConsumed.into()),
                };
                finish.call(outcome).unwrap_or(Step::Done)
            }
        })
        .with_cleanup_bound(Some(0))
    }
    /// Build a synchronous callback whose captured value is consumed by one execution.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn sync_once_with_storage(
        storage: &EffectConstruction<R, E>,
        callback: impl FnOnce() -> A + Send + 'static,
    ) -> Self {
        Self::try_sync_once_with_storage(
            storage,
            move || Ok::<A, std::convert::Infallible>(callback()),
            |never| match never {},
        )
    }
    /// Read a projected value from the execution environment on each run.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn service_with_storage(
        storage: &EffectConstruction<R, E>,
        project: impl Fn(&R) -> A + Send + Sync + 'static,
    ) -> Self {
        Self::new_in(storage, move |environment, _, finish| {
            let outcome = catch_unwind(AssertUnwindSafe(|| project(&environment)))
                .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Success);
            finish.call(outcome).unwrap_or(Step::Done)
        })
        .with_cleanup_bound(Some(0))
    }
    /// Installs a region-backed native future recipe using the supplied scope pool.
    pub(crate) fn scoped_future_with_storage<F, P>(
        storage: &EffectConstruction<R, E>,
        scopes: &crate::PreparedScopePool<E>,
        factory: F,
    ) -> Self
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext, crate::PreparedScope<E>) -> P + Send + Sync + 'static,
    {
        let cleanup_bound = scopes.cleanup_retained_entries();
        let scopes = match scopes.try_clone() {
            Ok(scopes) => scopes,
            Err(error) => return Self::construction_refused(storage, error),
        };
        let frame = match storage.recipes.reserve::<RegionScopedFutureRecipe<F, E>>() {
            Ok(frame) => frame,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Self {
            operation: Recipe::RegionOperation {
                owner: frame.share(RegionScopedFutureRecipe {
                    factory,
                    scopes,
                    on_capacity: storage.on_capacity,
                }),
                invoke: Self::execute_scoped_future::<F, P>,
                on_capacity: storage.on_capacity,
                cleanup_bound,
            },
        }
    }
    /// Starts scoped execution with the retained recipe's capacity policy.
    fn execute_scoped_future<F, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext, crate::PreparedScope<E>) -> P + Send + Sync + 'static,
    {
        // SAFETY: the paired constructor stores precisely this immutable record.
        let mapper = unsafe {
            owner
                .pointer()
                .cast::<RegionScopedFutureRecipe<F, E>>()
                .as_ref()
        }
        .on_capacity;
        Self::prepare_native(
            owner,
            environment,
            context,
            finish,
            mapper,
            Self::start_scoped_future::<F, P>,
        )
    }
    /// Admits a resource scope and the native run before constructing the scoped future.
    fn start_scoped_future<F, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: impl std::borrow::Borrow<Context>,
        finish: Finish<A, E>,
    ) -> Step
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext, crate::PreparedScope<E>) -> P + Send + Sync + 'static,
    {
        let context: &Context = std::borrow::Borrow::borrow(&context);
        // SAFETY: the exact constructor/thunk pairing retains this shared record.
        let recipe = unsafe {
            owner
                .pointer()
                .cast::<RegionScopedFutureRecipe<F, E>>()
                .as_ref()
        };
        let mapper = recipe.on_capacity;
        let refuse = |finish: Finish<A, E>, error| {
            finish
                .call(runtime::capacity_failure(mapper, error))
                .unwrap_or(Step::Done)
        };
        let scope_owner = match recipe.scopes.checkout() {
            Ok(owner) => owner,
            Err(error) => return refuse(finish, error),
        };
        let scope = match scope_owner.handle() {
            Ok(scope) => scope,
            Err(error) => return refuse(finish, error),
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        let closing = match scope_owner.reserve_close_ordinary::<A>(pool, context) {
            Ok(closing) => closing,
            Err(error) => return refuse(finish, error),
        };
        let after = match pool.reserve() {
            Ok(after) => after,
            Err(error) => return refuse(finish, error),
        };
        let body_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return refuse(finish, error),
        };
        let finish = Once::prepared(after, move |outcome| {
            closing
                .dispatch(outcome, prepared_graph::Continuation(finish))
                .0
        });
        match crate::internal::runtime_storage::prepare_composed_future(
            pool,
            move || RegionScopedFutureRun::<P, R, F, E> {
                state: RegionScopedState::Init {
                    environment,
                    context: body_context,
                    scope,
                },
                marker: PhantomData,
                owner,
            },
            finish,
        ) {
            Ok(step) => step,
            Err((error, finish)) => refuse(finish, error),
        }
    }
    /// Produce an expected error from a reusable callback on each run.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn fail_with_storage(
        storage: &EffectConstruction<R, E>,
        callback: impl Fn() -> E + Send + Sync + 'static,
    ) -> Self {
        Self::try_sync_with_storage(storage, move || Err(callback()), std::convert::identity)
    }
    /// Produce a defect while retaining its diagnostic ownership for each run.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn die_with_storage(storage: &EffectConstruction<R, E>, defect: Defect) -> Self {
        Self::new_in(storage, move |_, _, finish| {
            finish
                .call(Exit::Die(defect.try_clone().unwrap_or_else(Defect::from)))
                .unwrap_or(Step::Done)
        })
        .with_cleanup_bound(Some(0))
    }
    /// Move an already constructed terminal outcome into one execution.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_exit_once_with_storage(
        storage: &EffectConstruction<R, E>,
        outcome: Exit<A, E>,
    ) -> Self {
        let cleanup_bound = match &outcome {
            Exit::FinalizationFailed(details) => details.rest.mapping_bound(),
            Exit::Success(_) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted => Some(0),
        };
        let capture = OnceCapture::new(outcome);
        Self::new_in(storage, move |_, _, finish| {
            let outcome = capture
                .take()
                .unwrap_or_else(|| Exit::Die(LibraryDefect::WorkflowConsumed.into()));
            finish.call(outcome).unwrap_or(Step::Done)
        })
        .with_cleanup_bound(cleanup_bound)
    }
    /// Clone a captured result on each run and expose its success or expected error.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_result_with_storage(storage: &EffectConstruction<R, E>, value: Result<A, E>) -> Self
    where
        A: Clone + Sync,
        E: Clone + Sync,
    {
        Self::try_sync_with_storage(storage, move || value.clone(), std::convert::identity)
    }
    /// Move a captured result into one execution without cloning its payload.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_result_once_with_storage(
        storage: &EffectConstruction<R, E>,
        value: Result<A, E>,
    ) -> Self {
        Self::try_sync_once_with_storage(storage, move || value, std::convert::identity)
    }
    /// Build a reusable asynchronous recipe receiving the environment and cancellation, with explicit error mapping.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn try_future_with_env_with_storage<X, F, M, P>(
        storage: &EffectConstruction<R, E>,
        factory: F,
        on_error: M,
    ) -> Self
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: Fn(Arc<R>, Cancellation) -> P + Send + Sync + 'static,
        M: Fn(X) -> E + Send + Sync + 'static,
    {
        let frame = match storage.recipes.reserve::<RegionFutureRecipe<F, M, E>>() {
            Ok(frame) => frame,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Self {
            operation: Recipe::RegionOperation {
                owner: frame.share(RegionFutureRecipe {
                    factory,
                    on_error,
                    on_capacity: storage.on_capacity,
                }),
                invoke: Self::execute_future_with_env::<X, F, M, P>,
                on_capacity: storage.on_capacity,
                cleanup_bound: Some(0),
            },
        }
    }
    /// Starts the retained fallible future recipe through regional admission.
    fn execute_future_with_env<X, F, M, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: Fn(Arc<R>, Cancellation) -> P + Send + Sync + 'static,
        M: Fn(X) -> E + Send + Sync + 'static,
    {
        // SAFETY: the constructor pairs the exact immutable callback record
        // with this thunk, and owner retains that record.
        let on_capacity = unsafe {
            owner
                .pointer()
                .cast::<RegionFutureRecipe<F, M, E>>()
                .as_ref()
        }
        .on_capacity;
        Self::prepare_native(
            owner,
            environment,
            context,
            finish,
            on_capacity,
            Self::start_future_with_env::<X, F, M, P>,
        )
    }
    /// Admits the native run record before initializing the environment-aware future.
    fn start_future_with_env<X, F, M, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: impl std::borrow::Borrow<Context>,
        finish: Finish<A, E>,
    ) -> Step
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: Fn(Arc<R>, Cancellation) -> P + Send + Sync + 'static,
        M: Fn(X) -> E + Send + Sync + 'static,
    {
        let context: &Context = std::borrow::Borrow::borrow(&context);
        // SAFETY: the same paired thunk protocol as execute_future_with_env.
        let on_capacity = unsafe {
            owner
                .pointer()
                .cast::<RegionFutureRecipe<F, M, E>>()
                .as_ref()
        }
        .on_capacity;
        let refuse = |finish: Finish<A, E>, error| {
            finish
                .call(runtime::capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done)
        };
        let cancellation = match context.cancellation.try_clone() {
            Ok(cancellation) => cancellation,
            Err(error) => return refuse(finish, error),
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        match crate::internal::runtime_storage::prepare_future(
            pool,
            move || RegionFutureRun::<P, R, F, M, E> {
                pending: None,
                environment: Some(environment),
                cancellation: Some(cancellation),
                marker: PhantomData,
                owner,
            },
            finish,
        ) {
            Ok(step) => step,
            Err((error, finish)) => refuse(finish, error),
        }
    }
    /// Build a reusable success-valued future receiving the environment and cancellation.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_future_with_env_with_storage<P>(
        storage: &EffectConstruction<R, E>,
        factory: impl Fn(Arc<R>, Cancellation) -> P + Send + Sync + 'static,
    ) -> Self
    where
        P: Future<Output = A> + Send + 'static,
    {
        Self::try_future_with_env_with_storage(
            storage,
            move |environment, cancellation| {
                let pending = factory(environment, cancellation);
                async move { Ok::<A, std::convert::Infallible>(pending.await) }
            },
            |never| match never {},
        )
    }
    /// Build a reusable fallible future receiving cancellation and mapping its expected error.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn try_future_with_storage<X, F, M, P>(
        storage: &EffectConstruction<R, E>,
        factory: F,
        on_error: M,
    ) -> Self
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: Fn(Cancellation) -> P + Send + Sync + 'static,
        M: Fn(X) -> E + Send + Sync + 'static,
    {
        Self::try_future_with_env_with_storage(
            storage,
            move |_, cancellation| factory(cancellation),
            on_error,
        )
    }
    /// Build a reusable success-valued future receiving cancellation.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_future_with_storage<F, P>(storage: &EffectConstruction<R, E>, factory: F) -> Self
    where
        P: Future<Output = A> + Send + 'static,
        F: Fn(Cancellation) -> P + Send + Sync + 'static,
    {
        Self::from_future_with_env_with_storage(storage, move |_, cancellation| {
            factory(cancellation)
        })
    }
    /// Build a fallible asynchronous factory and error mapper consumed by one execution.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn try_future_once_with_storage<X, F, M, P>(
        storage: &EffectConstruction<R, E>,
        factory: F,
        on_error: M,
    ) -> Self
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: FnOnce(Cancellation) -> P + Send + 'static,
        M: FnOnce(X) -> E + Send + 'static,
    {
        Self::try_future_once_build_with_storage(storage, || (factory, on_error))
    }

    /// Admits storage before constructing a one-shot fallible future factory.
    pub(crate) fn try_future_once_build_with_storage<X, F, M, P>(
        storage: &EffectConstruction<R, E>,
        build: impl FnOnce() -> (F, M),
    ) -> Self
    where
        X: Send + 'static,
        P: Future<Output = Result<A, X>> + Send + 'static,
        F: FnOnce(Cancellation) -> P + Send + 'static,
        M: FnOnce(X) -> E + Send + 'static,
    {
        let on_capacity = storage.on_capacity;
        Self::new_in_build(storage, || {
            let capture = OnceCapture::new(build());
            move |_, context, finish| {
                let refuse = |finish: Finish<A, E>, error| {
                    finish
                        .call(runtime::capacity_failure(on_capacity, error))
                        .unwrap_or(Step::Done)
                };
                let cancellation = match context.cancellation.try_clone() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return refuse(finish, error),
                };
                let Some(pool) = context.frames() else {
                    return refuse(finish, MemoryError::MissingRuntimeStorage);
                };
                match crate::internal::runtime_storage::prepare_future(
                    pool,
                    || {
                        // prepare_future reserves all pending/finish storage before
                        // invoking this closure. Refusal therefore cannot claim F.
                        let candidate = capture.take();
                        async move {
                            match candidate {
                                Some((factory, on_error)) => match factory(cancellation).await {
                                    Ok(value) => Exit::Success(value),
                                    Err(error) => Exit::Fail(on_error(error)),
                                },
                                None => Exit::Die(LibraryDefect::FutureFactoryConsumed.into()),
                            }
                        }
                    },
                    finish,
                ) {
                    Ok(step) => step,
                    Err((error, finish)) => refuse(finish, error),
                }
            }
        })
    }
    /// Build a success-valued asynchronous factory consumed by one execution.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_future_once_with_storage<F, P>(
        storage: &EffectConstruction<R, E>,
        factory: F,
    ) -> Self
    where
        P: Future<Output = A> + Send + 'static,
        F: FnOnce(Cancellation) -> P + Send + 'static,
    {
        Self::try_future_once_with_storage(
            storage,
            move |cancellation| {
                let pending = factory(cancellation);
                async move { Ok::<A, std::convert::Infallible>(pending.await) }
            },
            |never| match never {},
        )
    }
    /// Pending and completion layouts for a contextual future constructed in
    /// a recipe pool. The retained recipe also stays live while the future runs.
    #[must_use]
    pub const fn stored_exit_future_with_context_layouts<F, P>(_: &F) -> (Layout, Layout)
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
    {
        crate::internal::runtime_storage::FutureReservation::<
            RegionContextFutureRun<P, R, F, E>,
            A,
            E,
        >::layouts()
    }

    /// Build a reusable future receiving the environment and native context and returning a complete exit.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_exit_future_with_context_with_storage<F, P>(
        storage: &EffectConstruction<R, E>,
        factory: F,
    ) -> Self
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
    {
        let frame = match storage.recipes.reserve::<RegionContextFutureRecipe<F, E>>() {
            Ok(frame) => frame,
            Err(error) => return Self::construction_refused(storage, error),
        };
        Self {
            operation: Recipe::RegionOperation {
                owner: frame.share(RegionContextFutureRecipe {
                    factory,
                    on_capacity: storage.on_capacity,
                }),
                invoke: Self::execute_context_future::<F, P>,
                on_capacity: storage.on_capacity,
                cleanup_bound: None,
            },
        }
    }
    /// Starts the retained native-context future recipe.
    fn execute_context_future<F, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
    {
        // SAFETY: the paired constructor initialized this exact callback record.
        let mapper = unsafe {
            owner
                .pointer()
                .cast::<RegionContextFutureRecipe<F, E>>()
                .as_ref()
        }
        .on_capacity;
        Self::prepare_native(
            owner,
            environment,
            context,
            finish,
            mapper,
            Self::start_context_future::<F, P>,
        )
    }
    /// Admits the native run and captures its context before constructing the future.
    fn start_context_future<F, P>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        P: Future<Output = Exit<A, E>> + Send + 'static,
        F: Fn(Arc<R>, crate::NativeContext) -> P + Send + Sync + 'static,
    {
        // SAFETY: the same paired callback record remains owned here.
        let mapper = unsafe {
            owner
                .pointer()
                .cast::<RegionContextFutureRecipe<F, E>>()
                .as_ref()
        }
        .on_capacity;
        let refuse = |finish: Finish<A, E>, error| {
            finish
                .call(runtime::capacity_failure(mapper, error))
                .unwrap_or(Step::Done)
        };
        let pool = match context.frames().map(FramePool::try_clone) {
            Some(Ok(pool)) => pool,
            Some(Err(error)) => return refuse(finish, error),
            None => return refuse(finish, MemoryError::MissingRuntimeStorage),
        };
        match crate::internal::runtime_storage::prepare_future(
            &pool,
            move || RegionContextFutureRun::<P, R, F, E> {
                pending: None,
                environment: Some(environment),
                context: Some(crate::NativeContext::from_context(context)),
                marker: PhantomData,
                owner,
            },
            finish,
        ) {
            Ok(step) => step,
            Err((error, finish)) => refuse(finish, error),
        }
    }
    /// Clone a captured optional success on each run, computing an expected error when absent.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_option_with_storage(
        storage: &EffectConstruction<R, E>,
        value: Option<A>,
        missing: impl Fn() -> E + Send + Sync + 'static,
    ) -> Self
    where
        A: Clone + Sync,
    {
        Self::try_sync_with_storage(
            storage,
            move || value.clone().ok_or_else(&missing),
            std::convert::identity,
        )
    }
    /// Move a captured optional success into one run, consuming the missing-value callback only if needed.
    /// Captures are single-use; executing the recipe again reports a consumed-value defect.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn from_option_once_with_storage(
        storage: &EffectConstruction<R, E>,
        value: Option<A>,
        missing: impl FnOnce() -> E + Send + 'static,
    ) -> Self {
        Self::try_sync_once_with_storage(
            storage,
            move || value.ok_or_else(missing),
            std::convert::identity,
        )
    }
    /// Transform expected errors and cleanup errors using the supplied prepared cleanup capacity.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn map_error_with_storage<X: Send + 'static, F>(
        self,
        storage: &EffectConstruction<R, X>,
        cleanup: &crate::PreparedCleanupConfig<X>,
        transform: F,
    ) -> Effect<A, X, R>
    where
        F: Fn(E) -> X + Send + Sync + 'static,
    {
        let Some(bound) = self.cleanup_bound() else {
            return Effect::construction_refused(storage, MemoryError::UnsupportedRunContract);
        };
        if let Err(error) = crate::PreparedExitMapper::validate_bound(cleanup, bound) {
            return Effect::construction_refused(storage, error);
        }
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        self.fold_exit_admitted(
            storage,
            move || crate::PreparedExitMapper::admit_bounded(&cleanup, bound),
            move |outcome, mapper, _, _, finish| {
                let outcome = catch_unwind(AssertUnwindSafe(|| mapper.map(outcome, &transform)))
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                finish.call(outcome).unwrap_or(Step::Done)
            },
        )
        .with_cleanup_bound(Some(bound))
    }
    /// Fold an exit using admitted continuation storage and retained recipe backing.
    pub(crate) fn fold_exit_with_storage<B: Send + 'static, X: Send + 'static, F>(
        self,
        storage: &EffectConstruction<R, X>,
        callback: F,
    ) -> Effect<B, X, R>
    where
        F: Fn(Exit<A, E>, Arc<R>, Context, Finish<B, X>) -> Step + Send + Sync + 'static,
    {
        self.fold_exit_admitted(
            storage,
            || Ok(()),
            move |outcome, (), environment, context, finish| {
                callback(outcome, environment, context, finish)
            },
        )
    }

    /// Stores a fold over the source exit and a separate callback admission step.
    fn fold_exit_admitted<B: Send + 'static, X: Send + 'static, P: Send + 'static, F, G>(
        self,
        storage: &EffectConstruction<R, X>,
        admission: G,
        callback: F,
    ) -> Effect<B, X, R>
    where
        F: Fn(Exit<A, E>, P, Arc<R>, Context, Finish<B, X>) -> Step + Send + Sync + 'static,
        G: Fn() -> Result<P, MemoryError> + Send + Sync + 'static,
    {
        let frame = match storage
            .recipes
            .reserve::<RegionExitRecipe<A, E, R, F, X, G>>()
        {
            Ok(frame) => frame,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        Effect {
            operation: Recipe::RegionOperation {
                owner: frame.share(RegionExitRecipe {
                    source: self,
                    callback,
                    admission,
                    on_capacity: storage.on_capacity,
                }),
                invoke: Self::execute_exit_fold::<B, X, P, F, G>,
                on_capacity: storage.on_capacity,
                cleanup_bound: None,
            },
        }
    }

    /// Starts the regional exit fold with the retained recipe's capacity mapper.
    fn execute_exit_fold<B: Send + 'static, X: Send + 'static, P: Send + 'static, F, G>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<B, X>,
    ) -> Step
    where
        F: Fn(Exit<A, E>, P, Arc<R>, Context, Finish<B, X>) -> Step + Send + Sync + 'static,
        G: Fn() -> Result<P, MemoryError> + Send + Sync + 'static,
    {
        // SAFETY: fold_exit_with_storage pairs this thunk with the exact recipe.
        let on_capacity = unsafe {
            owner
                .pointer()
                .cast::<RegionExitRecipe<A, E, R, F, X, G>>()
                .as_ref()
        }
        .on_capacity;
        Effect::<B, X, R>::prepare_native(
            owner,
            environment,
            context,
            finish,
            on_capacity,
            Self::call_exit_fold::<B, X, P, F, G>,
        )
    }

    /// Reserves fold continuations and callback resources before running the source.
    fn call_exit_fold<B: Send + 'static, X: Send + 'static, P: Send + 'static, F, G>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<B, X>,
    ) -> Step
    where
        F: Fn(Exit<A, E>, P, Arc<R>, Context, Finish<B, X>) -> Step + Send + Sync + 'static,
        G: Fn() -> Result<P, MemoryError> + Send + Sync + 'static,
    {
        // SAFETY: the paired constructor initialized this exact immutable recipe.
        let recipe = unsafe {
            owner
                .pointer()
                .cast::<RegionExitRecipe<A, E, R, F, X, G>>()
                .as_ref()
        };
        let on_capacity = recipe.on_capacity;
        let refuse = |finish: Finish<B, X>, error| {
            finish
                .call(runtime::capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done)
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        let next = match pool.reserve() {
            Ok(frame) => frame,
            Err(error) => return refuse(finish, error),
        };
        let resume = match pool.reserve() {
            Ok(frame) => frame,
            Err(error) => return refuse(finish, error),
        };
        let admitted = match (recipe.admission)() {
            Ok(admitted) => admitted,
            Err(error) => return refuse(finish, error),
        };
        let source = recipe.source.clone();
        let selected = Arc::clone(&environment);
        let selected_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return refuse(finish, error),
        };
        source.execute(
            environment,
            context,
            Once::prepared(next, move |outcome| {
                Step::More(Once::prepared(resume, move |()| {
                    // SAFETY: owner remains retained throughout callback invocation.
                    let recipe = unsafe {
                        owner
                            .pointer()
                            .cast::<RegionExitRecipe<A, E, R, F, X, G>>()
                            .as_ref()
                    };
                    (recipe.callback)(outcome, admitted, selected, selected_context, finish)
                }))
            }),
        )
    }

    /// Recover an expected failure by running the callback-selected effect in the same context.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn catch_all_with_storage(
        self,
        storage: &EffectConstruction<R, E>,
        recover: impl Fn(E) -> Self + Send + Sync + 'static,
    ) -> Self {
        self.fold_exit_with_storage(storage, move |outcome, environment, context, finish| {
            match outcome {
                Exit::Fail(error) => match catch_unwind(AssertUnwindSafe(|| recover(error))) {
                    Ok(program) => program.execute(environment, context, finish),
                    Err(panic) => finish
                        .call(Exit::Die(Defect::from_panic(panic)))
                        .unwrap_or(Step::Done),
                },
                other @ (Exit::Success(_)
                | Exit::Die(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => finish.call(other).unwrap_or(Step::Done),
            }
        })
    }

    /// Expose success and expected failure as a successful `Result`, preserving other exit channels.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn either_with_storage(
        self,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<Result<A, E>, E, R> {
        let cleanup_bound = self.cleanup_bound();
        self.fold_exit_with_storage(storage, |outcome, _, _, finish| {
            let outcome = match outcome {
                Exit::Success(value) => Exit::Success(Ok(value)),
                Exit::Fail(error) => Exit::Success(Err(error)),
                Exit::Die(defect) => Exit::Die(defect),
                Exit::Interrupted => Exit::Interrupted,
                Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
            };
            finish.call(outcome).unwrap_or(Step::Done)
        })
        .with_cleanup_bound(cleanup_bound)
    }

    /// Map a primary defect into an expected error, preserving other exit channels.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn sandbox_with_storage(
        self,
        storage: &EffectConstruction<R, E>,
        on_defect: impl Fn(Defect) -> E + Send + Sync + 'static,
    ) -> Self {
        let cleanup_bound = self.cleanup_bound();
        self.fold_exit_with_storage(storage, move |outcome, _, _, finish| {
            let outcome = catch_unwind(AssertUnwindSafe(|| match outcome {
                Exit::Die(defect) => Exit::Fail(on_defect(defect)),
                other @ (Exit::Success(_)
                | Exit::Fail(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => other,
            }))
            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            finish.call(outcome).unwrap_or(Step::Done)
        })
        .with_cleanup_bound(cleanup_bound)
    }

    /// Transform successful values using a reusable callback stored in the supplied recipe pool.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn map_with_storage<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        transform: impl Fn(A) -> B + Send + Sync + 'static,
    ) -> Effect<B, E, R> {
        match self.try_compose_pool::<B, _, false>(
            &storage.recipes,
            || transform,
            storage.on_capacity,
        ) {
            Ok(effect) => effect,
            Err((error, _source)) => Effect::construction_refused(storage, error),
        }
    }
    /// Continue successful execution with a callback-selected effect in the same environment.
    /// Recipe admission uses `storage`; physical refusal follows its configured capacity mapper.
    pub fn flat_map_with_storage<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        next: impl Fn(A) -> Effect<B, E, R> + Send + Sync + 'static,
    ) -> Effect<B, E, R> {
        match self.try_compose_pool::<B, _, true>(&storage.recipes, || next, storage.on_capacity) {
            Ok(effect) => effect,
            Err((error, _source)) => Effect::construction_refused(storage, error),
        }
    }

    /// Admits startup and continuation storage for a regional composition.
    fn execute_composition<B, F, const FLAT: bool>(
        owner: SharedRuntimeFrame,
        environment: Arc<R>,
        context: Context,
        finish: Finish<B, E>,
    ) -> Step
    where
        B: Send + 'static,
        F: RegionCompose<A, B, E, R, FLAT> + Send + Sync + 'static,
    {
        // SAFETY: the paired constructor initialized this exact composite;
        // its owner retains the immutable value throughout this access.
        let on_capacity = unsafe {
            owner
                .pointer()
                .cast::<RegionComposition<A, E, R, F>>()
                .as_ref()
        }
        .on_capacity;
        let refuse = |finish: Finish<B, E>, error| {
            let outcome = catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            finish.call(outcome).unwrap_or(Step::Done)
        };
        let Some(pool) = context.frames() else {
            return refuse(finish, MemoryError::MissingRuntimeStorage);
        };
        let next = match pool.reserve() {
            Ok(frame) => frame,
            Err(error) => return refuse(finish, error),
        };
        let start = match pool.reserve() {
            Ok(frame) => frame,
            Err(error) => return refuse(finish, error),
        };
        let instrumentation = match InstrumentationReservation::reserve(pool) {
            Ok(reservation) => reservation,
            Err(error) => return refuse(finish, error),
        };
        let captures =
            (|| Ok::<_, MemoryError>((context.try_capture()?, context.try_capture()?)))();
        let (restore_context, operation_context) = match captures {
            Ok(captures) => captures,
            Err(error) => return refuse(finish, error),
        };
        let (finish, tag) = instrumentation.finish(finish, restore_context);
        let step = Step::More(Once::prepared(
            start,
            RegionComposeStart::<A, B, E, R, F, FLAT> {
                owner,
                environment,
                context: operation_context,
                finish,
                next,
            },
        ));
        runtime::instrument_step_reserved(step, context, tag)
    }

    /// Exact callback frame layout for a dependent synchronous recipe, without
    /// supplying a value or invoking its factory.
    #[must_use]
    pub const fn dependent_sync_recipe_layout<I, F>(_: &impl FnOnce(I) -> F) -> Layout
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        Layout::new::<F>()
    }

    /// Exact composite frame layout for [`Self::try_bind_reserved_sync_in`].
    /// The factory argument is a type witness and is not invoked.
    #[must_use]
    pub const fn reserved_sync_bind_recipe_layout<B, X, F, G>(_: &F) -> Layout
    where
        B: Send + 'static,
        X: Send + 'static,
        F: Fn(A) -> G + Send + Sync + 'static,
        G: Fn(&R) -> Result<B, X> + Send + Sync + 'static,
    {
        Effect::<B, X, R>::dependent_sync_recipe_layout(&Self::reserved_sync_bind::<B, X, F, G>)
    }

    /// Bind a reserved synchronous Effect to a dependent synchronous recipe,
    /// yielding another reserved synchronous Effect, with no ordinary
    /// interpreter or heap fallback. A construction refusal returns the
    /// unchanged predecessor alongside `MemoryError` without invoking either
    /// callback or destroying an unsupported ordinary recipe at this boundary.
    ///
    /// Each invocation reserves the dependent recipe through execution `R`
    /// before invoking the predecessor. Only success constructs and installs
    /// the dependent callback in that reservation. Predecessor errors map to
    /// the new `E` via `map_error`; checkout refusal uses `on_capacity`.
    ///
    /// Both callbacks run in one prepared synchronous leaf, with no yield or
    /// cancellation checkpoint *between* them. The result can be used as a
    /// reserved gate by [`Self::try_bind_reserved_scheduled_in`].
    #[allow(clippy::result_large_err, clippy::too_many_arguments)]
    ///
    /// # Errors
    ///
    /// Returns the checked source-representation or composite-storage refusal
    /// together with the original source. No source execution starts here.
    pub fn try_bind_reserved_sync_in<B, X, F, G>(
        self,
        environment: &R,
        composite_pool: impl FnOnce(&R) -> &FramePool<'static>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        factory: F,
        map_error: fn(E) -> X,
        on_capacity: fn(MemoryError) -> X,
    ) -> Result<Effect<B, X, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        X: Send + 'static,
        F: Fn(A) -> G + Send + Sync + 'static,
        G: Fn(&R) -> Result<B, X> + Send + Sync + 'static,
    {
        if let Some(error) = self.reserved_sync_refusal() {
            return Err((error, self));
        }
        let reservation = match composite_pool(environment).reserve() {
            Ok(reservation) => reservation,
            Err(error) => return Err((error, self)),
        };
        let left = self.into_reserved_sync()?;
        Ok(Effect::<B, X, R>::install_sync_recipe(
            reservation,
            Self::reserved_sync_bind::<B, X, F, G>(ReservedSyncBind {
                left,
                callback_pool,
                factory,
                map_error,
                on_capacity,
            }),
            on_capacity,
        ))
    }

    /// Builds a synchronous bind using an admitted callback frame for the successor.
    fn reserved_sync_bind<B, X, F, G>(
        input: ReservedSyncBind<A, E, R, F, X>,
    ) -> impl Fn(&R) -> Result<B, X> + Send + Sync + 'static
    where
        B: Send + 'static,
        X: Send + 'static,
        F: Fn(A) -> G + Send + Sync + 'static,
        G: Fn(&R) -> Result<B, X> + Send + Sync + 'static,
    {
        let ReservedSyncBind {
            left: (owner, invoke),
            callback_pool,
            factory,
            map_error,
            on_capacity,
        } = input;
        move |env| {
            let reservation = callback_pool(env).reserve::<G>().map_err(on_capacity)?;
            let value = invoke(&owner, env).map_err(map_error)?;
            Effect::<B, X, R>::call_installed_sync(reservation, factory(value), on_capacity, env)
        }
    }

    /// Layout of a one-shot prepared graph recipe. The factory is only a type
    /// witness here; it is not called.
    #[must_use]
    pub const fn prepared_graph_recipe_layout<I, D>(_: &impl FnOnce(I) -> D) -> Layout
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        Layout::new::<PreparedGraphRecipe<D, E>>()
    }

    /// Identify the stored description type from its original recipe factory
    /// without calling or retaining that factory.
    #[must_use]
    pub const fn prepared_graph_recipe_witness<I, D>(_: &impl FnOnce(I) -> D) -> PhantomData<D>
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        PhantomData
    }

    /// Exact execution callback frame layout for [`Self::prepared_read_recipe`].
    /// Each dispatched iteration uses one callback frame.
    #[must_use]
    pub const fn prepared_read_callback_layout<S: Send + 'static>() -> Layout {
        Layout::new::<PreparedReadStep<S, E>>()
    }

    /// Describe one owned read for the prepared interpreter. Acquisition and
    /// extraction execute inside a resource scope with a separate drop finalizer.
    /// The pure guard controls repetition; `step` performs one blocking operation.
    /// Initial provider admission precedes the first guard. After a successful
    /// step, both retirement tickets settle before cancellation and the guard
    /// are checked for rearm.
    ///
    /// Use this in a factory over `I` with [`Self::try_prepared_graph_in`] for a
    /// one-shot literal Effect. The same factory supplies its layout and witness,
    /// including when used as the dependent recipe of a prepared graph bind.
    /// Describing the read neither admits nor runs it. The blocking provider must
    /// already be published (unkeyed) at admission.
    ///
    /// # Safety
    /// `I`, the acquired state, and the callback inputs must retain their own
    /// backing through worker and working-set teardown, including driver
    /// abandonment. Owning `S` is not sufficient: no state returned to the
    /// resource, outcome, destructor, or side effect may depend on provider-owned
    /// backing after retirement.
    #[must_use]
    pub unsafe fn prepared_read_recipe<I: Send + 'static, S: Send + 'static>(
        input: I,
        acquire: fn(I, &R) -> Result<S, E>,
        keep_reading: fn(&S) -> bool,
        step: fn(&mut S) -> Exit<(), E>,
        extract: fn(&mut S) -> Exit<A, E>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        R: HasPreparedProvider<(), E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<(), E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        // Acquisition needs execution R; the prepared sync role does not
        // express this fallible environment-borrowing leaf.
        let acquired = prepared_graph::ready(move |env: &R| match acquire(input, env) {
            Ok(state) => Exit::Success(Mutex::new(Some(state))),
            Err(error) => Exit::Fail(error),
        });
        crate::effect_prepare! {
            description;
            program: ::effect::effect_using! {
                acquire: acquired,
                body: move |state: ResourceValue<Mutex<Option<S>>>| {
                    crate::effect_prepare! {
                        description;
                        program: ::effect::effect! {
                            bind;
                            program: ::effect::effect_try_sync! {
                                once;
                                body: move || {
                                    let guard = state.try_clone().map_err(on_capacity)?;
                                    let reader = state.try_clone().map_err(on_capacity)?;
                                    Ok((guard, reader, state))
                                },
                            },
                            body: move |(guard, reader, output)| {
                                // The macro-lowered while-loop rearms before
                                // checking the guard; this protected edge does not.
                                let reads = prepared_graph::while_loop_check_before_rearm(
                                    // Extraction reports an invalid or empty view.
                                    move || guard.with(|slot| {
                                        lock_read_state(slot).as_ref().is_some_and(keep_reading)
                                    }).unwrap_or(false),
                                    // SAFETY: the caller supplies the non-escape contract.
                                    move || unsafe {
                                        Self::prepared_read_iteration(
                                            reader.try_clone(), step, callback_pool, on_capacity,
                                        )
                                    },
                                    on_capacity,
                                );
                                crate::effect_prepare! {
                                    description;
                                    program: ::effect::effect! {
                                        bind;
                                        program: reads,
                                         body: move |()| { Self::prepared_read_extract(output, extract) },
                                    },
                                }
                            },
                        },
                    }
                },
            },
        }
    }

    /// Extracts the prepared result from a reader whose scope remains published.
    fn prepared_read_extract<S: Send + 'static>(
        output: ResourceValue<Mutex<Option<S>>>,
        extract: fn(&mut S) -> Exit<A, E>,
    ) -> impl prepared_graph::Description<Value = A, Error = E, Env = R> {
        prepared_graph::ready(move |_: &R| {
            match output.with(|slot| lock_read_state(slot).as_mut().map(extract)) {
                Ok(Some(outcome)) => outcome,
                Ok(None) => Exit::Die(LibraryDefect::ResourceScopeEnded.into()),
                Err(defect) => Exit::Die(defect),
            }
        })
    }

    // SAFETY contract is the same as prepared_read_recipe.
    /// Builds a prepared native read iteration with a retiring blocking worker.
    ///
    /// # Safety
    /// The worker input must satisfy the non-escape requirements of the prepared read recipe.
    unsafe fn prepared_read_iteration<S: Send + 'static>(
        reader: Result<ResourceValue<Mutex<Option<S>>>, MemoryError>,
        step: fn(&mut S) -> Exit<(), E>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl prepared_graph::Description<Value = (), Error = E, Env = R>
    where
        R: HasPreparedProvider<(), E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<(), E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        let owner = crate::effect_prepare! {
            description;
            program: ::effect::effect_try_sync! {
                once;
                body: move || reader.map_err(on_capacity),
            },
        };
        Effect::<(), E, R>::bind_prepared_recipe(
            owner,
            callback_pool,
            on_capacity,
            move |reservation: FrameReservation<'static, PreparedReadStep<S, E>>, reader| {
                let worker = move |environment: prepared_graph::Environment<R>| {
                    // Preserve the publication check, but the owned step does
                    // not borrow R and needs no environment lock across I/O.
                    std::future::ready(match environment.with(|_| ()) {
                        Ok(()) => {
                            let frame = reservation.share(PreparedReadStep { reader, step });
                            // SAFETY: this owner holds the exact shared payload just installed.
                            let callback = unsafe {
                                frame.pointer().cast::<PreparedReadStep<S, E>>().as_ref()
                            };
                            callback.run()
                        }
                        Err(defect) => Exit::Die(defect),
                    })
                };
                // SAFETY: the caller guarantees non-escape through retirement.
                unsafe {
                    prepared_graph::scheduled_retiring::<_, (), E, R, BlockingProvider>(worker)
                }
            },
        )
    }

    /// Store a one-shot prepared graph recipe in a frame from the construction
    /// environment. Refusal drops `input` without calling `factory`; there is
    /// no fallback. The factory assembles a description, not a running graph.
    /// Clones share that description and only one dispatch can take it.
    ///
    /// Use [`Self::into_prepared_graph`] at the execution boundary. Ordinary
    /// execution fails through `on_capacity` with `UnsupportedRunContract`.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe reservation refusal before invoking `factory`
    /// or transferring its input into the prepared graph recipe.
    pub fn try_prepared_graph_in<I, D>(
        environment: &R,
        pool: impl FnOnce(&R) -> &FramePool<'static>,
        input: I,
        factory: impl FnOnce(I) -> D,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Result<Self, MemoryError>
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        let reservation = pool(environment).reserve()?;
        Ok(Self::install_prepared_graph_recipe(
            reservation,
            factory(input),
            on_capacity,
            on_consumed,
        ))
    }

    /// Installs a prepared graph alongside its concrete descriptor type identity.
    fn install_prepared_graph_recipe<D: 'static + Send>(
        reservation: FrameReservation<'static, PreparedGraphRecipe<D, E>>,
        graph: D,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Self {
        let CheckedPreparedGraph { owner, .. } =
            Self::install_prepared_graph_owner(reservation, graph, on_consumed);
        Self {
            operation: Recipe::PreparedGraph {
                owner,
                payload_type: TypeId::of::<PreparedGraphRecipe<D, E>>(),
                on_capacity,
            },
        }
    }

    /// Places a one-shot prepared graph in the checked descriptor frame.
    fn install_prepared_graph_owner<D: 'static + Send>(
        reservation: FrameReservation<'static, PreparedGraphRecipe<D, E>>,
        graph: D,
        on_consumed: fn() -> E,
    ) -> CheckedPreparedGraph<D> {
        CheckedPreparedGraph {
            owner: reservation.share(PreparedGraphRecipe {
                graph: Mutex::new(Some(graph)),
                on_consumed,
            }),
            descriptor: PhantomData,
        }
    }

    /// Lower the recipe into the existing prepared graph, without taking the
    /// stored description until dispatch. The supplied factory identifies its
    /// concrete type and is not called. A mismatched or unsupported recipe
    /// (or a refused clone) is returned unchanged with its error.
    ///
    /// The enclosing graph admits the stored graph's full typed demand before
    /// dispatch. No nested interpreter or ordinary Effect execution is used.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_graph<I, D>(
        self,
        _: &impl FnOnce(I) -> D,
    ) -> Result<
        impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        (MemoryError, Self),
    >
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        self.into_prepared_graph_with_witness(PhantomData::<D>)
    }

    /// Like [`Self::into_prepared_graph`], but identify the stored type with a
    /// witness rather than a recipe factory.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_graph_with_witness<D>(
        self,
        _: PhantomData<D>,
    ) -> Result<
        impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        (MemoryError, Self),
    >
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        let (owner, ()) = self.into_prepared_graph_owner::<D, _>(|| Ok(()))?;
        Ok(Self::prepared_graph_from_owner(owner))
    }

    #[allow(clippy::result_large_err)]
    /// Checks a graph recipe's type and preflight before transferring its owner.
    fn into_prepared_graph_owner<D, T>(
        self,
        preflight: impl FnOnce() -> Result<T, MemoryError>,
    ) -> Result<(CheckedPreparedGraph<D>, T), (MemoryError, Self)>
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        match self.operation {
            Recipe::PreparedGraph {
                owner,
                payload_type,
                on_capacity,
            } if payload_type == TypeId::of::<PreparedGraphRecipe<D, E>>() => {
                let checked = match preflight() {
                    Ok(checked) => checked,
                    Err(error) => {
                        return Err((
                            error,
                            Self {
                                operation: Recipe::PreparedGraph {
                                    owner,
                                    payload_type,
                                    on_capacity,
                                },
                            },
                        ));
                    }
                };
                Ok((
                    CheckedPreparedGraph {
                        owner,
                        descriptor: PhantomData,
                    },
                    checked,
                ))
            }
            operation @ Recipe::Refused { error, .. } => Err((error, Self { operation })),
            operation @ (Recipe::Ordinary(_)
            | Recipe::Reserved { .. }
            | Recipe::PreparedGraph { .. }
            | Recipe::RegionOperation { .. }) => {
                Err((MemoryError::UnsupportedRunContract, Self { operation }))
            }
        }
    }

    /// Lowers a retained graph owner into a descriptor claimed on execution.
    fn prepared_graph_from_owner<D>(
        CheckedPreparedGraph { owner, .. }: CheckedPreparedGraph<D>,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
    {
        let take = runtime::prepared_graph::ready(move |_: &R| {
            // SAFETY: the installer pairs the frame with its exact payload
            // TypeId, checked when constructing the typed owner. The owner
            // keeps the frame live and the mutex serializes all takes.
            let recipe = unsafe { owner.pointer().cast::<PreparedGraphRecipe<D, E>>().as_ref() };
            let graph = recipe
                .graph
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            graph.map_or_else(|| Exit::Fail((recipe.on_consumed)()), Exit::Success)
        });
        crate::effect_prepare! {
            description;
            program: ::effect::effect! {
                bind;
                program: take,
                body: move |graph| { graph },
            },
        }
    }

    /// Identify the sync bind's stored description for checked lowering or
    /// use as the predecessor of another bind. Neither witness supplies work.
    #[must_use]
    pub fn prepared_graph_sync_bind_recipe_witness<B, D, F, G>(
        _: PhantomData<D>,
        _: &F,
    ) -> PhantomData<
        impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
        + use<A, E, R, B, D, F, G>,
    >
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_witness(
            &Self::prepared_graph_sync_bind::<B, D, F, G>,
        )
    }

    /// Exact composite frame layout for [`Self::try_bind_prepared_graph_sync_in`].
    /// Both arguments are type witnesses; neither factory runs.
    #[must_use]
    pub const fn prepared_graph_sync_bind_recipe_layout<B, D, F, G>(
        _: PhantomData<D>,
        _: &F,
    ) -> Layout
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_layout(
            &Self::prepared_graph_sync_bind::<B, D, F, G>,
        )
    }

    /// Bind a checked one-shot prepared graph Effect to a dependent reserved
    /// synchronous Effect, yielding another one-shot Effect. The witness
    /// identifies the stored predecessor type; it cannot supply work.
    ///
    /// The composite frame is reserved from construction `R` before moving
    /// the checked predecessor owner. Rejection or reservation refusal returns
    /// the original Effect. Neither operation runs during construction.
    ///
    /// After graph admission, execution `R` supplies the callback frame before
    /// the predecessor runs. Only predecessor success can enter the dependent
    /// leaf, which installs the callback in that frame. Non-success exits
    /// retain their original channels and do not call the factory.
    #[allow(clippy::result_large_err, clippy::too_many_arguments)]
    ///
    /// # Errors
    ///
    /// Returns the checked source-representation or composite-storage refusal
    /// together with the original source. No source execution starts here.
    pub fn try_bind_prepared_graph_sync_in<B, D, F, G>(
        self,
        _: PhantomData<D>,
        environment: &R,
        composite_pool: impl FnOnce(&R) -> &FramePool<'static>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        factory: F,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
    {
        let (predecessor, reservation) =
            self.into_prepared_graph_owner::<D, _>(|| composite_pool(environment).reserve())?;
        Ok(Effect::<B, E, R>::install_prepared_graph_recipe(
            reservation,
            Self::prepared_graph_sync_bind::<B, D, F, G>(PreparedGraphSyncBind {
                predecessor,
                callback_pool,
                factory,
                on_capacity,
            }),
            on_capacity,
            on_consumed,
        ))
    }

    /// Lower the composite at the prepared interpreter boundary. The
    /// witnesses only identify its stored type.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_graph_sync_bind<B, D, F, G>(
        operation: Effect<B, E, R>,
        _: PhantomData<D>,
        _: &F,
    ) -> RecipeLowering<
        impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        B,
        E,
        R,
    >
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
    {
        operation.into_prepared_graph(&Self::prepared_graph_sync_bind::<B, D, F, G>)
    }

    /// Lowers a prepared predecessor and a frame-backed synchronous successor.
    fn prepared_graph_sync_bind<B, D, F, G>(
        input: PreparedGraphSyncBind<D, R, E, F>,
    ) -> impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
    {
        Effect::<B, E, R>::bind_prepared_sync(
            Self::prepared_graph_from_owner(input.predecessor),
            input.callback_pool,
            input.factory,
            input.on_capacity,
        )
    }

    /// Exact composite layout for [`Self::try_bind_prepared_graph_then_in`].
    /// Size the separate successor pool with its own recipe layout.
    #[must_use]
    pub const fn prepared_graph_then_recipe_layout<B, D, N, F>(_: PhantomData<D>, _: &F) -> Layout
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        N: runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        F: FnOnce(A) -> N + Send + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_layout(&Self::prepared_graph_then::<B, D, N, F>)
    }

    /// Identify the composite's exact stored shape without invoking either recipe.
    #[must_use]
    pub fn prepared_graph_then_recipe_witness<B, D, N, F>(
        _: PhantomData<D>,
        _: &F,
    ) -> PhantomData<
        impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
        + use<A, E, R, B, D, N, F>,
    >
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        N: runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        F: FnOnce(A) -> N + Send + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_witness(&Self::prepared_graph_then::<B, D, N, F>)
    }

    /// Compose a checked one-shot Effect with a dependent prepared recipe
    /// under the same interpreter. The successor factory is the interpreter
    /// shape of that recipe: it must only assemble the description, not run it.
    /// It is not called during construction or admission.
    ///
    /// Construction refusal returns the unchanged predecessor. Execution
    /// admits both shapes before dispatch, then reserves the successor's
    /// recipe frame through `R` before taking the predecessor. Only success
    /// installs the successor, in that reservation. Non-success skips it.
    /// There is no second reservation, ordinary run, or nested interpreter.
    #[allow(clippy::result_large_err, clippy::too_many_arguments)]
    ///
    /// # Errors
    ///
    /// Returns the checked source-representation or composite-storage refusal
    /// together with the original source. No source execution starts here.
    pub fn try_bind_prepared_graph_then_in<B, D, N, F>(
        self,
        _: PhantomData<D>,
        environment: &R,
        composite_pool: impl FnOnce(&R) -> &FramePool<'static>,
        successor_pool: fn(&R) -> &FramePool<'static>,
        factory: F,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        N: runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        F: FnOnce(A) -> N + Send + 'static,
    {
        let (predecessor, reservation) =
            self.into_prepared_graph_owner::<D, _>(|| composite_pool(environment).reserve())?;
        Ok(Effect::<B, E, R>::install_prepared_graph_recipe(
            reservation,
            Self::prepared_graph_then::<B, D, N, F>(PreparedGraphThen {
                predecessor,
                successor_pool,
                factory,
                on_capacity,
                on_consumed,
            }),
            on_capacity,
            on_consumed,
        ))
    }

    /// Lowers a prepared predecessor and admits the graph constructed from its value.
    fn prepared_graph_then<B, D, N, F>(
        input: PreparedGraphThen<D, R, E, F>,
    ) -> impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        N: runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        F: FnOnce(A) -> N + Send + 'static,
    {
        Effect::<B, E, R>::bind_prepared_recipe(
            Self::prepared_graph_from_owner(input.predecessor),
            input.successor_pool,
            input.on_capacity,
            move |reservation, value| {
                let recipe = Effect::<B, E, R>::install_prepared_graph_owner(
                    reservation,
                    (input.factory)(value),
                    input.on_consumed,
                );
                Effect::<B, E, R>::prepared_graph_from_owner(recipe)
            },
        )
    }

    /// Identify the stored description of a literal retiring blocking bind.
    /// Neither witness supplies work or allows constructing the description.
    #[must_use]
    pub fn prepared_graph_blocking_retiring_bind_recipe_witness<B, D, F, G>(
        _: PhantomData<D>,
        _: &F,
    ) -> PhantomData<
        impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
        + use<A, E, R, B, D, F, G>,
    >
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
        R: HasPreparedProvider<B, E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<B, E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        Effect::<B, E, R>::prepared_graph_recipe_witness(
            &Self::prepared_graph_blocking_retiring_bind::<B, D, F, G>,
        )
    }

    /// Exact composite frame layout for [`Self::try_bind_prepared_graph_blocking_retiring_in`].
    /// The dependent callback frame uses [`Effect::dependent_sync_recipe_layout`].
    #[must_use]
    pub const fn prepared_graph_blocking_retiring_bind_recipe_layout<B, D, F, G>(
        _: PhantomData<D>,
        _: &F,
    ) -> Layout
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
        R: HasPreparedProvider<B, E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<B, E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        Effect::<B, E, R>::prepared_graph_recipe_layout(
            &Self::prepared_graph_blocking_retiring_bind::<B, D, F, G>,
        )
    }

    /// Bind a checked one-shot prepared graph Effect to a dependent retiring
    /// blocking Effect. Construction checks the predecessor witness and
    /// reserves the composite frame without running either operation. Refusal
    /// returns the original predecessor.
    ///
    /// Execution requires an already-published, unkeyed provider environment.
    /// After graph admission, execution `R` reserves the callback frame before
    /// running the predecessor. Only predecessor success can install the
    /// callback, once, in that frame. The blocking result is retained until
    /// both retirement tickets settle. Lower the resulting literal Effect
    /// with [`Effect::into_prepared_graph_with_witness`].
    ///
    /// # Safety
    /// As with [`Effect::bind_prepared_blocking_retiring`], incoming values and
    /// captures must retain their own backing through worker and working-set
    /// teardown, even if the driver is abandoned; this does not snapshot the
    /// predecessor's output owners. No callback outcome, capture destruction,
    /// or side effect may leave live state dependent on provider-owned backing
    /// after settlement. There is no provider output owner for later use.
    /// These guarantees must hold for every execution of the returned Effect.
    #[allow(clippy::result_large_err, clippy::too_many_arguments)]
    ///
    /// # Errors
    ///
    /// Returns the checked source-representation or composite-storage refusal
    /// together with the original source. No source execution starts here.
    pub unsafe fn try_bind_prepared_graph_blocking_retiring_in<B, D, F, G>(
        self,
        _: PhantomData<D>,
        environment: &R,
        composite_pool: impl FnOnce(&R) -> &FramePool<'static>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        factory: F,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
        R: HasPreparedProvider<B, E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<B, E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        let (predecessor, reservation) =
            self.into_prepared_graph_owner::<D, _>(|| composite_pool(environment).reserve())?;
        let input = RetiringBlockingBind(PreparedGraphSyncBind {
            predecessor,
            callback_pool,
            factory,
            on_capacity,
        });
        Ok(Effect::<B, E, R>::install_prepared_graph_recipe(
            reservation,
            Self::prepared_graph_blocking_retiring_bind::<B, D, F, G>(input),
            on_capacity,
            on_consumed,
        ))
    }

    /// Uses an admitted callback frame to run a retiring blocking successor.
    fn prepared_graph_blocking_retiring_bind<B, D, F, G>(
        RetiringBlockingBind(input): RetiringBlockingBind<D, R, E, F>,
    ) -> impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
    where
        B: Send + 'static,
        D: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: FnOnce(A) -> G + Send + 'static,
        G: Fn(&R) -> Result<B, E> + Send + Sync + 'static,
        R: HasPreparedProvider<B, E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<B, E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        // SAFETY: only the unsafe literal constructor can supply the sealed
        // inputs and it requires the same backing and non-escape guarantees.
        unsafe {
            Effect::<B, E, R>::bind_prepared_blocking_retiring(
                Self::prepared_graph_from_owner(input.predecessor),
                input.callback_pool,
                input.factory,
                input.on_capacity,
            )
        }
    }

    /// Identify a scheduled bind's stored description type without calling the
    /// future factory or exposing the graph builder.
    #[must_use]
    pub fn reserved_scheduled_bind_recipe_witness<B, K, F, P>(
        _: &F,
    ) -> PhantomData<impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>>
    where
        B: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<B, E, K>,
        F: FnOnce(A) -> P + Send + 'static,
        P: Future<Output = Result<B, E>> + Send + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_witness(
            &Self::reserved_scheduled_bind::<B, K, F, P>,
        )
    }

    /// Layout of the composite recipe for [`Self::try_bind_reserved_scheduled_in`].
    /// The future factory is a type witness only; it is not invoked.
    #[must_use]
    pub const fn reserved_scheduled_bind_recipe_layout<B, K, F, P>(_: &F) -> Layout
    where
        B: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<B, E, K>,
        F: FnOnce(A) -> P + Send + 'static,
        P: Future<Output = Result<B, E>> + Send + 'static,
    {
        Effect::<B, E, R>::prepared_graph_recipe_layout(
            &Self::reserved_scheduled_bind::<B, K, F, P>,
        )
    }

    /// Layout of the dependent callback recipe, reserved from execution `R`.
    /// The recipe owns both the factory and the successful gate value until
    /// the worker takes them. The future itself has separate prepared storage.
    #[must_use]
    pub const fn scheduled_callback_recipe_layout<F, P>(_: &F) -> Layout
    where
        F: FnOnce(A) -> P,
    {
        Layout::new::<(F, A)>()
    }

    /// Consume a reserved synchronous gate into a one-shot literal Effect
    /// followed by one future on the selected retaining prepared provider.
    ///
    /// The construction environment supplies `composite_pool`. Ordinary
    /// gates and prepared graph gates are unsupported, and a refused gate
    /// returns its original memory error. Construction refusal returns the
    /// unchanged gate alongside the error. No callback runs at construction.
    ///
    /// At prepared execution, graph/provider admission precedes dispatch.
    /// The execution environment then supplies `callback_pool` before the
    /// gate runs; recipe refusal is mapped through `on_capacity`. Only gate
    /// success transfers the value into that reservation; the worker starts
    /// the factory only after its cancellation check. No second recipe
    /// checkout is needed. This does not establish settlement for any work
    /// the supplied future detaches.
    #[allow(clippy::result_large_err, clippy::too_many_arguments)]
    ///
    /// # Errors
    ///
    /// Returns the checked source-representation or composite-storage refusal
    /// together with the original source. No source execution starts here.
    pub fn try_bind_reserved_scheduled_in<B, K, F, P>(
        self,
        environment: &R,
        composite_pool: impl FnOnce(&R) -> &FramePool<'static>,
        callback_pool: fn(&R) -> &FramePool<'static>,
        factory: F,
        on_capacity: fn(MemoryError) -> E,
        on_consumed: fn() -> E,
    ) -> Result<Effect<B, E, R>, (MemoryError, Self)>
    where
        B: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<B, E, K>,
        F: FnOnce(A) -> P + Send + 'static,
        P: Future<Output = Result<B, E>> + Send + 'static,
    {
        if let Some(error) = self.reserved_sync_refusal() {
            return Err((error, self));
        }
        let reservation = match composite_pool(environment).reserve() {
            Ok(reservation) => reservation,
            Err(error) => return Err((error, self)),
        };
        let gate = self.into_reserved_sync()?;
        Ok(Effect::<B, E, R>::install_prepared_graph_recipe(
            reservation,
            Self::reserved_scheduled_bind::<B, K, F, P>(ReservedScheduledBind {
                gate,
                callback_pool,
                factory,
                on_capacity,
            }),
            on_capacity,
            on_consumed,
        ))
    }

    /// Lower the composite at the prepared interpreter boundary. The supplied
    /// factory is only a type witness; the stored factory is the one executed.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_reserved_scheduled_bind<B, K, F, P>(
        operation: Effect<B, E, R>,
        _: &F,
    ) -> RecipeLowering<
        impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>,
        B,
        E,
        R,
    >
    where
        B: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<B, E, K>,
        F: FnOnce(A) -> P + Send + 'static,
        P: Future<Output = Result<B, E>> + Send + 'static,
    {
        operation.into_prepared_graph(&Self::reserved_scheduled_bind::<B, K, F, P>)
    }

    /// Lowers a reserved gate and schedules the future built from its successful value.
    fn reserved_scheduled_bind<B, K, F, P>(
        input: ReservedScheduledBind<A, E, R, F>,
    ) -> impl runtime::prepared_graph::Description<Value = B, Error = E, Env = R>
    where
        B: Send + 'static,
        K: Send + 'static,
        R: HasPreparedProvider<B, E, K>,
        F: FnOnce(A) -> P + Send + 'static,
        P: Future<Output = Result<B, E>> + Send + 'static,
    {
        let ReservedScheduledBind {
            gate: (owner, invoke),
            callback_pool,
            factory,
            on_capacity,
        } = input;
        Effect::<B, E, R>::bind_prepared_recipe(
            Self::reserved_sync_leaf(owner, invoke),
            callback_pool,
            on_capacity,
            move |reservation: FrameReservation<'static, (F, A)>, value| {
                let mut callback = reservation.erase((factory, value));
                crate::effect_prepare! {
                    scheduled;
                    provider_kind: K,
                    body: move |_environment: runtime::prepared_graph::Environment<R>, _context| {
                        // SAFETY: the unique, never-pinned frame holds (F, A).
                        // The worker takes it once; on non-entry the frame
                        // drops the untouched pair.
                        let (factory, value) = unsafe { callback.take::<(F, A)>() };
                        let future = factory(value);
                        drop(callback);
                        async move {
                            match future.await {
                                Ok(value) => Exit::Success(value),
                                Err(error) => Exit::Fail(error),
                            }
                        }
                    },
                }
            },
        )
    }

    /// At the prepared execution boundary, sequence `left` before a dependent
    /// synchronous Effect. The enclosing graph admits both binds and the final
    /// leaf. Before dispatching `left`, reserve the dependent recipe frame
    /// from the execution environment. Refusal skips both business operations.
    ///
    /// Install the dependent Effect only on success, moving the preceding
    /// output into its recipe factory. Failure or interruption before that
    /// point drops the unused reservation. This is a one-shot graph
    /// description, not a prepared implementation of ordinary `flat_map`.
    pub fn bind_prepared_sync<L, F>(
        left: L,
        pool: impl FnOnce(&R) -> &FramePool<'static> + Send + 'static,
        factory: impl FnOnce(L::Value) -> F + Send + 'static,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        L: runtime::prepared_graph::Description<Error = E, Env = R>,
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        Self::bind_prepared_recipe(left, pool, on_capacity, move |reservation, value| {
            Self::installed_sync_leaf(reservation, factory, value, on_capacity)
        })
    }

    /// Like [`Self::bind_prepared_sync`], but install and run the dependent
    /// recipe on the prepared blocking worker selected by `R`. The enclosing
    /// graph admits the worker submission separately from recipe reservation.
    pub fn bind_prepared_blocking<L, F>(
        left: L,
        pool: impl FnOnce(&R) -> &FramePool<'static> + Send + 'static,
        factory: impl FnOnce(L::Value) -> F + Send + 'static,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        L: runtime::prepared_graph::Description<Error = E, Env = R>,
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
        R: HasPreparedProvider<A, E, BlockingProvider>,
    {
        Self::bind_prepared_recipe(left, pool, on_capacity, move |reservation, value| {
            crate::effect_prepare! {
                scheduled;
                provider_kind: BlockingProvider,
                body: move |environment, _context| {
                    std::future::ready(match environment.with(move |env| {
                        Self::invoke_installed_sync(reservation, factory(value), on_capacity, env)
                    }) {
                        Ok(outcome) => outcome,
                        Err(defect) => Exit::Die(defect),
                    })
                },
            }
        })
    }

    /// Run the dependent blocking Effect and wait for its provider entry to
    /// retire before continuing. The execution environment supplies the
    /// retirement reservation in addition to ordinary provider admission.
    /// This entry requires an already-published, unkeyed provider environment.
    /// The synchronous worker cannot be preempted once it starts; this path
    /// checks inherited cancellation without registering a graph waker.
    ///
    /// # Safety
    /// Incoming values and captures must retain their own backing through
    /// worker and working-set teardown, even if the driver is abandoned.
    /// This path does not snapshot the preceding graph's output owners.
    ///
    /// No callback outcome, capture destruction, or side effect may leave
    /// live state that depends on provider-owned backing after settlement.
    /// Unlike [`Self::bind_prepared_blocking`], there is no provider output
    /// owner to keep that backing alive through later interpretation.
    pub unsafe fn bind_prepared_blocking_retiring<L, F>(
        left: L,
        pool: impl FnOnce(&R) -> &FramePool<'static> + Send + 'static,
        factory: impl FnOnce(L::Value) -> F + Send + 'static,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        L: runtime::prepared_graph::Description<Error = E, Env = R>,
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
        R: HasPreparedProvider<A, E, BlockingProvider> + HasGraphRetirement,
        <R as HasPreparedProvider<A, E, BlockingProvider>>::WorkingSet: RetiringProviderWorkingSet,
    {
        Self::bind_prepared_recipe(left, pool, on_capacity, move |reservation, value| {
            // SAFETY: the caller supplies the non-escape guarantee. The
            // worker only wraps the resulting Exit in an inline Ready future.
            unsafe {
                runtime::prepared_graph::scheduled_retiring::<_, A, E, R, BlockingProvider>(
                    move |environment| {
                        std::future::ready(
                            match environment.with(move |env| {
                                Self::invoke_installed_sync(
                                    reservation,
                                    factory(value),
                                    on_capacity,
                                    env,
                                )
                            }) {
                                Ok(outcome) => outcome,
                                Err(defect) => Exit::Die(defect),
                            },
                        )
                    },
                )
            }
        })
    }

    /// Admits successor callback storage before a prepared bind consumes its value.
    fn bind_prepared_recipe<L, F, N>(
        left: L,
        pool: impl FnOnce(&R) -> &FramePool<'static> + Send + 'static,
        on_capacity: fn(MemoryError) -> E,
        next: impl FnOnce(FrameReservation<'static, F>, L::Value) -> N + Send + 'static,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        L: runtime::prepared_graph::Description<Error = E, Env = R>,
        N: runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        F: Send + 'static,
    {
        let reserve =
            runtime::prepared_graph::ready(move |env: &R| match pool(env).reserve::<F>() {
                Ok(reservation) => Exit::Success(reservation),
                Err(error) => Exit::Fail(on_capacity(error)),
            });
        crate::effect_prepare! {
            description;
            program: ::effect::effect! {
                bind;
                program: reserve,
                body: move |reservation| {
                    crate::effect_prepare! {
                        description;
                        program: ::effect::effect! {
                            bind;
                            program: left,
                            body: move |value| { next(reservation, value) },
                        },
                    }
                },
            },
        }
    }

    /// Installs and invokes a synchronous callback in its reserved successor frame.
    fn installed_sync_leaf<I, F>(
        reservation: FrameReservation<'static, F>,
        factory: impl FnOnce(I) -> F + Send + 'static,
        value: I,
        on_capacity: fn(MemoryError) -> E,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>
    where
        I: Send + 'static,
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        runtime::prepared_graph::ready(move |env: &R| {
            Self::invoke_installed_sync(reservation, factory(value), on_capacity, env)
        })
    }

    /// Converts invocation of the installed synchronous callback into a typed exit.
    fn invoke_installed_sync<F>(
        reservation: FrameReservation<'static, F>,
        callback: F,
        on_capacity: fn(MemoryError) -> E,
        env: &R,
    ) -> Exit<A, E>
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        match Self::call_installed_sync(reservation, callback, on_capacity, env) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(error),
        }
    }

    /// Publishes a reserved synchronous callback and invokes its installed value.
    fn call_installed_sync<F>(
        reservation: FrameReservation<'static, F>,
        callback: F,
        on_capacity: fn(MemoryError) -> E,
        env: &R,
    ) -> Result<A, E>
    where
        F: Fn(&R) -> Result<A, E> + Send + Sync + 'static,
    {
        let effect = Self::install_sync_recipe(reservation, callback, on_capacity);
        // The typed installer only produces a reserved recipe; do not enter
        // ordinary Effect execution to invoke it.
        let (owner, invoke) = effect
            .into_reserved_sync()
            .map_err(|(error, _)| on_capacity(error))?;
        invoke(&owner, env)
    }

    /// Retain the existing recipe backing without allocating another recipe.
    pub(crate) const fn cleanup_bound(&self) -> Option<usize> {
        match &self.operation {
            Recipe::Reserved { .. } | Recipe::Refused { .. } => Some(0),
            Recipe::RegionOperation { cleanup_bound, .. } => *cleanup_bound,
            Recipe::Ordinary(_) | Recipe::PreparedGraph { .. } => None,
        }
    }
    /// Records a proven cleanup bound on a native regional recipe.
    pub(crate) const fn with_cleanup_bound(mut self, bound: Option<usize>) -> Self {
        if let Recipe::RegionOperation { cleanup_bound, .. } = &mut self.operation {
            *cleanup_bound = bound;
        }
        self
    }
    /// Internal native leaves may install this guarantee only when every branch
    /// returns Success, Fail, Die or Interrupted without running nested work.
    pub(crate) const fn with_empty_cleanup(self) -> Self {
        self.with_cleanup_bound(Some(0))
    }
    ///
    /// # Errors
    ///
    /// Returns the selected regional ownership refusal. The original handle
    /// and its stored recipe or value remain unchanged.
    pub fn try_clone_recipe(&self) -> Result<Self, MemoryError> {
        let operation = match &self.operation {
            Recipe::Ordinary(operation) => Recipe::Ordinary(operation.clone()),
            Recipe::Reserved {
                owner,
                invoke,
                on_capacity,
            } => Recipe::Reserved {
                owner: owner.try_clone()?,
                invoke: *invoke,
                on_capacity: *on_capacity,
            },
            Recipe::PreparedGraph {
                owner,
                payload_type,
                on_capacity,
            } => Recipe::PreparedGraph {
                owner: owner.try_clone()?,
                payload_type: *payload_type,
                on_capacity: *on_capacity,
            },
            Recipe::RegionOperation {
                owner,
                invoke,
                on_capacity,
                cleanup_bound,
            } => Recipe::RegionOperation {
                owner: owner.try_clone()?,
                invoke: *invoke,
                on_capacity: *on_capacity,
                cleanup_bound: *cleanup_bound,
            },
            Recipe::Refused { error, .. } => return Err(*error),
        };
        Ok(Self { operation })
    }

    /// Returns the typed capacity policy attached to a regional or refused recipe.
    pub(crate) fn capacity_mapper(&self) -> Option<fn(MemoryError) -> E> {
        match &self.operation {
            Recipe::Ordinary(_) => None,
            Recipe::Reserved { on_capacity, .. }
            | Recipe::PreparedGraph { on_capacity, .. }
            | Recipe::RegionOperation { on_capacity, .. }
            | Recipe::Refused { on_capacity, .. } => Some(*on_capacity),
        }
    }
    /// Store a construction refusal without allocating another recipe or
    /// invoking the selected typed mapper before execution.
    pub fn construction_refused(storage: &EffectConstruction<R, E>, error: MemoryError) -> Self {
        Self::capacity_refused(error, storage.on_capacity)
    }
    /// Store a refusal against a real caller-selected pool without retaining
    /// another owner or invoking its typed error policy before execution.
    pub fn construction_refused_from_pool(
        _recipes: &FramePool<'static>,
        error: MemoryError,
        on_capacity: fn(MemoryError) -> E,
    ) -> Self {
        Self::capacity_refused(error, on_capacity)
    }
    /// Internal adapters retain their explicitly configured mapper even if
    /// retaining the selected construction pool itself is refused. This inert
    /// recipe needs no replacement allocation and never selects ambient storage.
    pub(crate) fn capacity_refused(error: MemoryError, on_capacity: fn(MemoryError) -> E) -> Self {
        Self {
            operation: Recipe::Refused { error, on_capacity },
        }
    }
    /// Copy only an already inert refusal, preserving its original lazy mapper.
    /// No recipe owner is retained and no value or callback can be duplicated.
    pub(crate) fn copy_construction_refusal(&self) -> Option<Self> {
        match &self.operation {
            Recipe::Refused { error, on_capacity } => {
                Some(Self::capacity_refused(*error, *on_capacity))
            }
            Recipe::Ordinary(_)
            | Recipe::Reserved { .. }
            | Recipe::PreparedGraph { .. }
            | Recipe::RegionOperation { .. } => None,
        }
    }
    /// Checked internal retention of a recipe or its existing inert refusal.
    /// Acquisition adapters must not replace the refused source's error mapper.
    pub(crate) fn try_clone_preserving_refusal(&self) -> Result<Self, MemoryError> {
        self.copy_construction_refusal()
            .map_or_else(|| self.try_clone_recipe(), Ok)
    }
    /// Report only this description's existing inline construction refusal.
    /// This does not preflight transitive recipes or runtime admission, and does
    /// not allocate or retain another recipe owner.
    #[must_use]
    pub const fn construction_error(&self) -> Option<MemoryError> {
        self.refused_error()
    }
    /// Returns the stored admission error for a refused recipe.
    const fn refused_error(&self) -> Option<MemoryError> {
        match &self.operation {
            Recipe::Refused { error, .. } => Some(*error),
            Recipe::Ordinary(_)
            | Recipe::Reserved { .. }
            | Recipe::PreparedGraph { .. }
            | Recipe::RegionOperation { .. } => None,
        }
    }

    /// Move a frame-backed synchronous recipe into the existing prepared
    /// interpreter. This does not run the callback or reserve another recipe
    /// frame. The enclosing prepared graph must admit its execution and
    /// continuation storage before dispatch.
    ///
    /// Rejection returns the original recipe to its owner without dropping
    /// it at this boundary. Ordinary recipes are unsupported; a refused
    /// clone returns its original capacity error. This entry does not make
    /// arbitrary Effect combinators eligible for prepared execution.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_sync(
        self,
    ) -> Result<
        impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        (MemoryError, Self),
    > {
        let (owner, invoke) = self.into_reserved_sync()?;
        Ok(Self::reserved_sync_leaf(owner, invoke))
    }

    /// Lowers a retained synchronous callback to a prepared leaf.
    fn reserved_sync_leaf(
        owner: SharedRuntimeFrame,
        invoke: ReservedInvoke<A, E, R>,
    ) -> impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R> {
        runtime::prepared_graph::ready(move |environment: &R| match invoke(&owner, environment) {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(error),
        })
    }

    /// Move a frame-backed synchronous recipe to the prepared blocking
    /// provider selected by the execution environment. Like
    /// [`Self::into_prepared_sync`], this is an interpreter boundary for one
    /// leaf, not a way to prepare ordinary combinators.
    ///
    /// Without a construction key, the environment must already be published
    /// when the enclosing graph admits provider and continuation resources.
    /// Admission refusal is reported separately from the callback's `E`.
    /// A callback that has started is not preemptible. It must not await or
    /// retire the environment it borrows.
    #[allow(clippy::result_large_err)]
    ///
    /// # Errors
    ///
    /// Returns the memory/recipe-contract refusal together with the original
    /// source effect if its stored representation cannot be lowered as requested.
    pub fn into_prepared_blocking(
        self,
    ) -> Result<
        impl runtime::prepared_graph::Description<Value = A, Error = E, Env = R>,
        (MemoryError, Self),
    >
    where
        R: HasPreparedProvider<A, E, BlockingProvider>,
    {
        let (owner, invoke) = self.into_reserved_sync()?;
        Ok(crate::effect_prepare! {
            scheduled;
            provider_kind: BlockingProvider,
            body: move |environment, _context| {
                std::future::ready(match environment.with(|env| invoke(&owner, env)) {
                    Ok(Ok(value)) => Exit::Success(value),
                    Ok(Err(error)) => Exit::Fail(error),
                    Err(defect) => Exit::Die(defect),
                })
            },
        })
    }

    /// Reports why a recipe cannot be lowered to a reserved synchronous callback.
    const fn reserved_sync_refusal(&self) -> Option<MemoryError> {
        match &self.operation {
            Recipe::Reserved { .. } => None,
            Recipe::Ordinary(_) | Recipe::PreparedGraph { .. } | Recipe::RegionOperation { .. } => {
                Some(MemoryError::UnsupportedRunContract)
            }
            Recipe::Refused { error, .. } => Some(*error),
        }
    }

    #[allow(clippy::result_large_err)]
    /// Extracts the reserved synchronous recipe or returns the original with its refusal.
    fn into_reserved_sync(self) -> RecipeLowering<ReservedRecipe<A, E, R>, A, E, R> {
        match self.operation {
            Recipe::Reserved { owner, invoke, .. } => Ok((owner, invoke)),
            operation @ (Recipe::Ordinary(_)
            | Recipe::PreparedGraph { .. }
            | Recipe::RegionOperation { .. }) => {
                Err((MemoryError::UnsupportedRunContract, Self { operation }))
            }
            operation @ Recipe::Refused { error, .. } => Err((error, Self { operation })),
        }
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    /// - `finish` (`Finish<A, E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    /// Tag this transition with its selected native context and restore that
    /// context before the caller continuation, without retaining thread guards.
    pub(crate) fn execute(self, env: Arc<R>, context: Context, finish: Finish<A, E>) -> Step {
        let on_capacity = self.capacity_mapper();
        let operation = match self.operation {
            Recipe::Reserved {
                owner,
                invoke,
                on_capacity,
            } => {
                return Self::execute_reserved_sync(
                    ReservedSyncAction::Invoke(owner, invoke),
                    on_capacity,
                    env,
                    context,
                    finish,
                );
            }
            Recipe::Refused { error, on_capacity } => {
                let outcome = catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                return finish.call(outcome).unwrap_or(Step::Done);
            }
            Recipe::RegionOperation { owner, invoke, .. } => {
                return invoke(owner, env, context, finish);
            }
            operation @ (Recipe::Ordinary(_) | Recipe::PreparedGraph { .. }) => operation,
        };
        runtime::operation_entry_with_mapper(
            context,
            finish,
            on_capacity,
            move |context, finish| {
                let (error, on_capacity) = match &operation {
                    Recipe::Ordinary(operation) => match operation.as_ref() {
                        Some(operation) => return operation(env, context, finish),
                        None => {
                            return runtime::finish(
                                finish,
                                Exit::Die(Defect::from(LibraryDefect::MissingEffectRecipe)),
                            );
                        }
                    },
                    Recipe::Refused { error, on_capacity } => (*error, on_capacity),
                    Recipe::Reserved { on_capacity, .. }
                    | Recipe::PreparedGraph { on_capacity, .. }
                    | Recipe::RegionOperation { on_capacity, .. } => {
                        (MemoryError::UnsupportedRunContract, on_capacity)
                    }
                };
                let outcome = catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            },
        )
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn(&R, &Context) -> Exit<A, E> + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn ready(
        callback: impl Fn(&R, &Context) -> Exit<A, E> + Send + Sync + 'static,
    ) -> Self {
        Self::new(move |env, context, finish| {
            let outcome = catch_unwind(AssertUnwindSafe(|| callback(&env, &context)))
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
            runtime::finish(finish, outcome)
        })
    }

    /// Fresh owned values can be produced without a Clone bound on A.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn() -> A + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn sync(callback: impl Fn() -> A + Send + Sync + 'static) -> Self {
        Self::ready(move |_, _| Exit::Success(callback()))
    }

    /// Build a reusable program that succeeds with a clone of `value` on each run.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn succeed(value: A) -> Self
    where
        A: Clone + Sync,
    {
        Self::sync(move || value.clone())
    }

    /// Build a reusable program that fails with a clone of the expected error on each run.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `error` (`E`): The error to propagate or record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn fail(error: E) -> Self
    where
        E: Clone + Sync,
    {
        Self::fail_with(move || error.clone())
    }

    /// Call the error factory on each run to produce a fresh expected failure.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn() -> E + Send + Sync + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn fail_with(callback: impl Fn() -> E + Send + Sync + 'static) -> Self {
        Self::ready(move |_, _| Exit::Fail(callback()))
    }

    /// Terminate with an unrecoverable defect instead of an expected `E` failure.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `defect` (`Defect`): The defect supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn die(defect: Defect) -> Self {
        Self::ready(move |_, _| Exit::Die(defect.try_clone().unwrap_or_else(Defect::from)))
    }

    /// Result errors are mapped explicitly; unwinding panics remain defects.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl Fn() -> Result<A, X> + Send + Sync + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_sync<X>(
        callback: impl Fn() -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        Self::ready(move |_, _| match callback() {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }

    /// Call `factory` on each run, then execute the newly constructed program.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> Self + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn defer(factory: impl Fn() -> Self + Send + Sync + 'static) -> Self {
        Self::new(
            move |env, context, finish| match catch_unwind(AssertUnwindSafe(&factory)) {
                Ok(program) => program.execute(env, context, finish),
                Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
            },
        )
    }

    /// Await protected cleanup after every started body outcome.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `finalizer` (`Effect<(), E, R>`): Cleanup description awaited after the primary outcome.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn ensuring(self, finalizer: Effect<(), E, R>) -> Self {
        self.ensuring_with(move |_| Release::from_effect(finalizer.clone()))
    }

    /// Inspect the borrowed primary outcome when constructing single-use
    /// cleanup, without requiring Clone on an expected error.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `finalizer` (`impl for<'outcome> Fn(PrimaryOutcomeRef<'outcome, E>) -> Release<E, R> + Send + Sync + 'static`): Cleanup description awaited after the primary outcome.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn ensuring_with(
        self,
        finalizer: impl for<'outcome> Fn(PrimaryOutcomeRef<'outcome, E>) -> Release<E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        ResourceBinding::new(Effect::succeed(()), move |(), reason| finalizer(reason))
            .use_with(move |_| self.clone())
    }

    /// The factory receives cooperative cancellation and runs once per execution.
    /// Wrapped futures may still require their own reactor/runtime services.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `F`: Bounds: `Future<Output = A> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn(Cancellation) -> F + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_future<F: Future<Output = A> + Send + 'static>(
        factory: impl Fn(Cancellation) -> F + Send + Sync + 'static,
    ) -> Self {
        Self::ordinary_future_exit(move |token| {
            let pending = factory(token);
            async move { Exit::Success(pending.await) }
        })
    }

    /// Construct a future using checked prepared frame storage selected by
    /// `run_with_frames`. Both its pinned payload and completion transition are
    /// physically reserved before invoking factory. Refusal is mapped explicitly
    /// to E, never a hidden defect. The future itself never falls back to system
    /// storage. Mapped refusal still uses ordinary continuation routing; other
    /// interpreter/context/description allocations remain unchanged.
    pub fn from_prepared_future<F: Future<Output = A> + Send + 'static>(
        factory: impl Fn(Cancellation) -> F + Send + Sync + 'static,
        on_capacity: impl Fn(crate::memory::MemoryError) -> E + Send + Sync + 'static,
    ) -> Self {
        Self::new(move |_, context, finish| {
            let failed = |finish, error| {
                let outcome = catch_unwind(AssertUnwindSafe(|| on_capacity(error)))
                    .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Fail);
                runtime::finish(finish, outcome)
            };
            let cancellation = match context.cancellation.try_clone() {
                Ok(cancellation) => cancellation,
                Err(error) => return failed(finish, error),
            };
            let Some(pool) = context.frames() else {
                return failed(finish, crate::memory::MemoryError::MissingRuntimeStorage);
            };
            match crate::internal::runtime_storage::prepare_future(
                pool,
                || {
                    let pending = factory(cancellation);
                    async move { Exit::Success(pending.await) }
                },
                finish,
            ) {
                Ok(step) => step,
                Err((error, finish)) => failed(finish, error),
            }
        })
    }

    /// Run a freshly created fallible future and map its error into `E`.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `X`: Bounds: `Send + 'static`.
    /// - `F`: Bounds: `Future<Output = Result<A, X>> + Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn(Cancellation) -> F + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_future<X: Send + 'static, F: Future<Output = Result<A, X>> + Send + 'static>(
        factory: impl Fn(Cancellation) -> F + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        let on_error = Arc::new(on_error);
        Self::ordinary_future_exit(move |token| {
            let pending = factory(token);
            let on_error = Arc::clone(&on_error);
            async move {
                match pending.await {
                    Ok(value) => Exit::Success(value),
                    Err(error) => Exit::Fail(on_error(error)),
                }
            }
        })
    }

    ///
    /// # Type parameters
    /// - `F`: Bounds: `Future<Output = Exit<A, E>> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn(Cancellation) -> F + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn future_exit(
        factory: impl Fn(Arc<R>, Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    ) -> Self {
        Self::new(factory)
    }

    /// Runs a native future and captures panics during construction and polling.
    fn ordinary_future_exit<F: Future<Output = Exit<A, E>> + Send + 'static>(
        factory: impl Fn(Cancellation) -> F + Send + Sync + 'static,
    ) -> Self {
        Self::future_exit(move |_, context, finish| {
            match catch_unwind(AssertUnwindSafe(|| factory(context.cancellation))) {
                Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
                Ok(pending) => Step::suspended(Box::pin(async move {
                    let outcome = AssertUnwindSafe(pending)
                        .catch_unwind()
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    runtime::finish(finish, outcome)
                })),
            }
        })
    }

    /// Read a service or value from the supplied environment when the program runs.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `project` (`impl Fn(&R) -> A + Send + Sync + 'static`): The project supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn service(project: impl Fn(&R) -> A + Send + Sync + 'static) -> Self {
        Self::ready(move |env, _| Exit::Success(project(env)))
    }

    /// Capture one shared environment and remove its requirement from the returned Effect.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `Effect<A, E, ()>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn provide(self, env: Arc<R>) -> Effect<A, E, ()> {
        Effect::new(move |_, context, finish| {
            self.clone().execute(Arc::clone(&env), context, finish)
        })
    }

    /// Project a parent environment into `R` for this subtree while preserving its run context.
    ///
    /// # Type parameters
    /// - `L`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `project` (`impl Fn(&L) -> R + Send + Sync + 'static`): The project supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<A, E, L>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    #[doc(alias = "provideSome")]
    pub fn provide_some<L: Send + Sync + 'static>(
        self,
        project: impl Fn(&L) -> R + Send + Sync + 'static,
    ) -> Effect<A, E, L> {
        self.provide_some_arc(move |env| Arc::new(project(env)))
    }

    /// Borrow a selected shared environment and retain the original run context.
    pub fn provide_some_arc<L: Send + Sync + 'static>(
        self,
        project: impl Fn(&L) -> Arc<R> + Send + Sync + 'static,
    ) -> Effect<A, E, L> {
        Effect::new(move |env, context, finish| {
            match catch_unwind(AssertUnwindSafe(|| project(&env))) {
                Ok(env) => self.clone().execute(env, context, finish),
                Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
            }
        })
    }

    /// Run this program, then build and run the dependent program from its success value.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `next` (`impl Fn(A) -> Effect<B, E, R> + Send + Sync + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Effect<B, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    #[doc(alias = "flatMap")]
    pub fn flat_map<B: Send + 'static>(
        self,
        next: impl Fn(A) -> Effect<B, E, R> + Send + Sync + 'static,
    ) -> Effect<B, E, R> {
        let next = Arc::new(next);
        workflow::reusable(move || {
            let next = Arc::clone(&next);
            workflow::bind(self.clone(), move |value| {
                let program = next(value);
                Workflow::new(move |env, context, finish| program.execute(env, context, finish))
            })
        })
    }

    /// Transform only the success value; preserve failures, defects, and interruption.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `transform` (`impl Fn(A) -> B + Send + Sync + 'static`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Effect<B, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn map<B: Send + 'static>(
        self,
        transform: impl Fn(A) -> B + Send + Sync + 'static,
    ) -> Effect<B, E, R> {
        let transform = Arc::new(transform);
        workflow::reusable(move || {
            let transform = Arc::clone(&transform);
            workflow::bind(self.clone(), move |value| {
                workflow::success(transform(value))
            })
        })
    }

    ///
    /// # Type parameters
    /// - `B`: Bounds: `Send + 'static`.
    /// - `E2`: Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `next` (`impl Fn(Exit<A, E>) -> Workflow<B, E2, R> + Send + Sync + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Effect<B, E2, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn bind_exit<B: Send + 'static, E2: Send + 'static>(
        self,
        next: impl Fn(Exit<A, E>) -> Workflow<B, E2, R> + Send + Sync + 'static,
    ) -> Effect<B, E2, R> {
        let next = Arc::new(next);
        Effect::new(move |env, context, finish| {
            let next = Arc::clone(&next);
            let execution_context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            self.clone().execute(
                Arc::clone(&env),
                execution_context,
                runtime::continuation(move |outcome| {
                    runtime::more(
                        move || match catch_unwind(AssertUnwindSafe(|| next(outcome))) {
                            Ok(program) => program.execute(env, context, finish),
                            Err(panic) => {
                                runtime::finish(finish, Exit::Die(Defect::from_panic(panic)))
                            }
                        },
                    )
                }),
            )
        })
    }

    /// Transform expected errors, including expected errors retained by failed cleanup.
    ///
    /// # Type parameters
    /// - `E2`: Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `transform` (`impl Fn(E) -> E2 + Send + Sync + 'static`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Effect<A, E2, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    #[doc(alias = "mapError")]
    pub fn map_error<E2: Send + 'static>(
        self,
        transform: impl Fn(E) -> E2 + Send + Sync + 'static,
    ) -> Effect<A, E2, R> {
        self.bind_exit(move |outcome| Workflow::from_exit(outcome.map_error(&transform)))
    }

    /// Recover an expected `Fail(E)` by running another Effect; leave other exits unchanged.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `recover` (`impl Fn(E) -> Self + Send + Sync + 'static`): The recover supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn catch_all(self, recover: impl Fn(E) -> Self + Send + Sync + 'static) -> Self {
        let recover = Arc::new(recover);
        self.bind_exit(move |outcome| match outcome {
            Exit::Fail(error) => {
                let recover = Arc::clone(&recover);
                Workflow::new(move |env, context, finish| {
                    match catch_unwind(AssertUnwindSafe(|| recover(error))) {
                        Ok(program) => program.execute(env, context, finish),
                        Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
                    }
                })
            }
            other @ (Exit::Success(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => Workflow::from_exit(other),
        })
    }

    /// Turn an expected failure into `Err(E)` data and a success into `Ok(A)` data.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Result<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn either(self) -> Effect<Result<A, E>, E, R> {
        self.bind_exit(|outcome| match outcome {
            Exit::Success(value) => workflow::success(Ok(value)),
            Exit::Fail(error) => workflow::success(Err(error)),
            Exit::Die(defect) => Workflow::from_exit(Exit::Die(defect)),
            Exit::Interrupted => Workflow::from_exit(Exit::Interrupted),
            Exit::FinalizationFailed(details) => {
                Workflow::from_exit(Exit::FinalizationFailed(details))
            }
        })
    }

    /// Observe the complete exit as data, retaining expected errors, defects,
    /// interruption and finalization failures without erasing their channels.
    /// This is useful for diagnostics and reactive state descriptions.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Exit<A, E>, std::convert::Infallible, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn materialize_exit(self) -> Effect<Exit<A, E>, std::convert::Infallible, R> {
        self.bind_exit(workflow::success)
    }

    /// Expose success or expected failure as a Rust `Result` value.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Result<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn result(self) -> Effect<Result<A, E>, E, R> {
        crate::effect! { either; program: self, }
    }
    /// Expose success as `Some(A)` and an expected failure as `None`.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Option<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn option(self) -> Effect<Option<A>, E, R> {
        effect_map! { program: crate::effect! { either; program: self, }, map: Result::ok, }
    }

    /// Map a top-level defect into the expected-error channel using `on_defect`.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `on_defect` (`impl Fn(Defect) -> E + Send + Sync + 'static`): The on defect supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn sandbox(self, on_defect: impl Fn(Defect) -> E + Send + Sync + 'static) -> Self {
        self.bind_exit(move |outcome| {
            Workflow::from_exit(match outcome {
                Exit::Die(defect) => Exit::Fail(on_defect(defect)),
                other @ (Exit::Success(_)
                | Exit::Fail(_)
                | Exit::Interrupted
                | Exit::FinalizationFailed(_)) => other,
            })
        })
    }

    /// Mask cancellation once this operation starts, then publish normally to
    /// its parent. A pre-cancelled run still does not start protected work.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn uninterruptible(self) -> Self {
        let on_capacity = self.capacity_mapper();
        Self::new(move |env, context, finish| {
            let protected = match context.try_protected_context() {
                Ok(protected) => protected,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        runtime::frame_capacity_failure(on_capacity, error),
                    );
                }
            };
            self.clone().execute(
                env,
                protected,
                runtime::continuation(move |outcome| {
                    context.record_protected_failure(&outcome);
                    runtime::finish(finish, outcome)
                }),
            )
        })
    }

    /// Mask cancellation with caller-selected recipe and restoration controls.
    /// Physical admission and the checked program alias precede protected work.
    pub fn uninterruptible_with_storage(self, storage: &EffectConstruction<R, E>) -> Self {
        let bound = self.cleanup_bound();
        let on_capacity = storage.on_capacity;
        Self::new_in(storage, move |environment, context, finish| {
            let prepare = (|| {
                let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let after = pool.reserve::<ProtectedFinish<A, E>>()?;
                let protected = context.try_protected()?;
                let program = self.try_clone_recipe()?;
                Ok::<_, MemoryError>((after, protected, program))
            })();
            match prepare {
                Ok((after, protected, program)) => program.execute(
                    environment,
                    protected,
                    Once::prepared(
                        after,
                        ProtectedFinish {
                            parent: context,
                            finish,
                        },
                    ),
                ),
                Err(error) => finish
                    .call(runtime::capacity_failure(on_capacity, error))
                    .unwrap_or(Step::Done),
            }
        })
        .with_cleanup_bound(bound)
    }

    /// Await protected cleanup if this operation's primary outcome is interrupted.
    /// Cleanup failures are appended without replacing that primary outcome.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `finalizer` (`Effect<(), E, R>`): Cleanup description awaited after the primary outcome.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn on_interrupt(self, finalizer: Effect<(), E, R>) -> Self {
        let on_capacity = self
            .capacity_mapper()
            .or_else(|| finalizer.capacity_mapper());
        Self::new(move |env, context, finish| {
            // Admit protected cleanup before the body can acquire anything.
            let protected = match context.try_protected_context() {
                Ok(protected) => protected,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        runtime::frame_capacity_failure(on_capacity, error),
                    );
                }
            };
            let finalizer = finalizer.clone();
            let execution_context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        runtime::frame_capacity_failure(on_capacity, error),
                    );
                }
            };
            self.clone().execute(
                Arc::clone(&env),
                execution_context,
                runtime::continuation(move |result| {
                    let result = runtime::publish(result, &context);
                    if !outcome::interrupted(&result) {
                        return runtime::finish(finish, result);
                    }
                    finalizer.execute(
                        env,
                        protected,
                        runtime::continuation(move |cleanup| {
                            runtime::finish(finish, outcome::append_cleanup(result, cleanup))
                        }),
                    )
                }),
            )
        })
    }

    /// Run two programs sequentially and return both successful values as a tuple.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type. Bounds: `Send + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `right` (`Effect<B, E, R>`): Right-hand operation composed with this one.
    ///
    /// # Returns
    /// Type: `Effect<(A, B), E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn zip<B: Send + 'static>(self, right: Effect<B, E, R>) -> Effect<(A, B), E, R> {
        workflow::reusable(move || {
            let right = right.clone();
            workflow::bind(self.clone(), move |left| {
                workflow::bind(right, move |right| workflow::success((left, right)))
            })
        })
    }

    /// Run the supplied programs sequentially and collect their successful values.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `programs` (`Vec<Self>`): The programs supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn all(programs: Vec<Self>) -> Effect<Vec<A>, E, R> {
        workflow::reusable(move || collect(programs.clone().into_iter(), Vec::new()))
    }

    /// Build and run one program per input in order, collecting the results.
    ///
    /// # Type parameters
    /// - `T`: Value or item type. Bounds: `Clone + Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `values` (`Vec<T>`): Owned values processed in their declared order.
    /// - `transform` (`impl Fn(T) -> Self + Send + Sync + 'static`): Callback applied to the selected value or error.
    ///
    /// # Returns
    /// Type: `Effect<Vec<A>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn for_each<T: Clone + Send + Sync + 'static>(
        values: Vec<T>,
        transform: impl Fn(T) -> Self + Send + Sync + 'static,
    ) -> Effect<Vec<A>, E, R> {
        let transform = Arc::new(transform);
        workflow::reusable(move || {
            traverse(
                values.clone().into_iter(),
                Arc::clone(&transform),
                Vec::new(),
            )
        })
    }

    /// Lift a stored Rust `Result` into a reusable Effect; each run clones its payload.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `value` (`Result<A, E>`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_result(value: Result<A, E>) -> Self
    where
        A: Clone + Sync,
        E: Clone + Sync,
    {
        Self::ready(move |_, _| match &value {
            Ok(value) => Exit::Success(value.clone()),
            Err(error) => Exit::Fail(error.clone()),
        })
    }

    /// Lift a stored `Option` into a reusable Effect, producing `E` when it is absent.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `value` (`Option<A>`): Value read, transformed, encoded, or stored by this operation.
    /// - `on_none` (`impl Fn() -> E + Send + Sync + 'static`): The on none supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_option(value: Option<A>, on_none: impl Fn() -> E + Send + Sync + 'static) -> Self
    where
        A: Clone + Sync,
    {
        Self::ready(move |_, _| {
            value.as_ref().map_or_else(
                || Exit::Fail(on_none()),
                |value| Exit::Success(value.clone()),
            )
        })
    }

    /// Execution starts when polled. Dropping this future abandons execution;
    /// use [`Self::run_cancellable`] when the host needs to request cancellation.
    /// This boundary creates a fresh, internal request source and does not read
    /// cancellation from the environment. It requires no execution services.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R>`.
    pub fn run(
        &self,
        env: Arc<R>,
    ) -> impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R> {
        let on_capacity = self.capacity_mapper();
        let refusal = self.refused_error();
        let program = self.clone();
        async move {
            match on_capacity {
                Some(mapper) => runtime::capacity_failure(
                    mapper,
                    refusal.unwrap_or(MemoryError::MissingRuntimeStorage),
                ),
                None => match Cancellation::try_new() {
                    Ok(cancellation) => runtime::evaluate(program, env, cancellation).await,
                    Err(error) => runtime::frame_capacity_failure(None, error),
                },
            }
        }
    }

    /// Reserve the run's root, terminal output and detached cancellation from
    /// the supplied authority before executing the first operation.
    pub fn run_with_frames(
        &self,
        env: Arc<R>,
        frames: crate::memory::RunFrames,
    ) -> impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R> {
        let on_capacity = self.capacity_mapper();
        let refusal = self.refused_error();
        let program = self.clone();
        async move {
            if let (Some(mapper), Some(error)) = (on_capacity, refusal) {
                return runtime::capacity_failure(mapper, error);
            }
            runtime::evaluate_frames(program, env, frames, None, on_capacity).await
        }
    }

    /// Run with the external cancellation source supplied by `R`.
    ///
    /// The accessor and all work are lazy. Request cancellation through the
    /// environment and continue awaiting to observe settlement. Environment
    /// projection within a run preserves its existing cancellation state.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R>`.
    pub fn run_cancellable(
        &self,
        env: Arc<R>,
    ) -> impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R>
    where
        R: HasCancellation,
    {
        let on_capacity = self.capacity_mapper();
        let refusal = self.refused_error();
        let program = self.clone();
        async move {
            if let Some(mapper) = on_capacity {
                return runtime::capacity_failure(
                    mapper,
                    refusal.unwrap_or(MemoryError::MissingRuntimeStorage),
                );
            }
            let cancellation =
                match catch_unwind(AssertUnwindSafe(|| env.cancellation().try_clone())) {
                    Ok(Ok(cancellation)) => cancellation,
                    Ok(Err(error)) => return runtime::frame_capacity_failure(None, error),
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            runtime::evaluate(program, env, cancellation).await
        }
    }

    /// The external-cancellation counterpart of `run_with_frames`. The existing
    /// accessor panic/cancellation publication rules are retained, with separate
    /// prepared cleanup storage selected by protected contexts.
    pub fn run_cancellable_with_frames(
        &self,
        env: Arc<R>,
        frames: crate::memory::RunFrames,
    ) -> impl Future<Output = Exit<A, E>> + Send + 'static + use<A, E, R>
    where
        R: HasCancellation,
    {
        let on_capacity = self.capacity_mapper();
        let refusal = self.refused_error();
        let program = self.clone();
        async move {
            if let (Some(mapper), Some(error)) = (on_capacity, refusal) {
                return runtime::capacity_failure(mapper, error);
            }
            let cancellation =
                match catch_unwind(AssertUnwindSafe(|| env.cancellation().try_clone())) {
                    Ok(Ok(cancellation)) => cancellation,
                    Ok(Err(error)) => return runtime::frame_capacity_failure(on_capacity, error),
                    Err(panic) => return Exit::Die(Defect::from_panic(panic)),
                };
            runtime::evaluate_frames(program, env, frames, Some(cancellation), on_capacity).await
        }
    }

    /// Admit the separate driver and observer in caller-owned frames. The
    /// returned error covers handle admission. Runtime storage refusals use the
    /// recipe's mapper, or the supplied mapper for an ordinary recipe.
    ///
    /// # Errors
    ///
    /// Returns recipe ownership, work-frame retention or owned-run control
    /// admission refusal before returning a driver and observer. Effect execution
    /// failures remain outcomes produced when the driver runs.
    pub fn try_owned_run_with_frames(
        &self,
        env: Arc<R>,
        frames: crate::memory::RunFrames,
        on_capacity: fn(MemoryError) -> E,
    ) -> OwnedRunAdmission<A, E> {
        self.owned_run_on_frames(env, frames, on_capacity, |_| Ok(None))
    }

    /// Admit a frame-backed owned run which reads the cancellation source
    /// selected by the environment when the driver first runs.
    ///
    /// # Errors
    ///
    /// Returns recipe ownership, work-frame retention or owned-run control
    /// admission refusal. Environment cancellation selection is deferred until
    /// the driver runs and its refusal is reported through that run's outcome.
    pub fn try_owned_run_cancellable_with_frames(
        &self,
        env: Arc<R>,
        frames: crate::memory::RunFrames,
        on_capacity: fn(MemoryError) -> E,
    ) -> OwnedRunAdmission<A, E>
    where
        R: HasCancellation,
    {
        self.owned_run_on_frames(env, frames, on_capacity, |env| {
            env.cancellation().try_clone().map(Some)
        })
    }

    /// Exact frame layout of the driver future reserved in `RunFrames::work` by
    /// `try_owned_run_with_frames` and `try_owned_run_cancellable_with_frames`.
    #[must_use]
    pub const fn owned_run_frame_layout() -> std::alloc::Layout {
        runtime::OwnedRunFramesFuture::<A, E, R>::layout()
    }

    /// Exact `RunFrames::work` layouts reserved at admission by `try_owned_run_with_frames`
    /// and `try_owned_run_cancellable_with_frames`: `[driver_future, completion_cell]`.
    #[must_use]
    pub const fn owned_run_work_layouts() -> [std::alloc::Layout; 2] {
        [
            Self::owned_run_frame_layout(),
            crate::owned_run::completion_layout::<A, E>(),
        ]
    }

    /// Admits independently owned driver and observer handles using selected run frames.
    fn owned_run_on_frames(
        &self,
        env: Arc<R>,
        frames: crate::memory::RunFrames,
        on_capacity: fn(MemoryError) -> E,
        select_cancellation: fn(&R) -> Result<Option<Cancellation>, MemoryError>,
    ) -> OwnedRunAdmission<A, E> {
        let mapper = self.capacity_mapper().unwrap_or(on_capacity);
        let program = self.try_clone_preserving_refusal()?;
        let work = frames.work.try_clone()?;
        crate::owned_run::owned_in(
            &work,
            runtime::OwnedRunFramesFuture::new(program, env, frames, mapper, select_cancellation),
        )
    }
}

impl<E: Send + 'static, R: Send + Sync + 'static> Effect<(), E, R> {
    /// Walk a fresh iterator sequentially without collecting per-item
    /// programs or results. The factory is reevaluated for each Effect run.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `Items`: Input collection or iterator type. Additional bound: `IntoIterator + 'static`. Additional bound: `:Item: Send + 'static`. Additional bound: `:IntoIter: Send + 'static`.
    ///
    /// # Parameters
    /// - `items` (`impl Fn() -> Items + Send + Sync + 'static`): The items supplied to this operation.
    /// - `body` (`impl Fn(Items::Item) -> Self + Send + Sync + 'static`): Application callback or effect executed inside the owning scope.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn for_each_sequential<Items>(
        items: impl Fn() -> Items + Send + Sync + 'static,
        body: impl Fn(Items::Item) -> Self + Send + Sync + 'static,
    ) -> Self
    where
        Items: IntoIterator + 'static,
        Items::Item: Send + 'static,
        Items::IntoIter: Send + 'static,
    {
        let body = Arc::new(body);
        workflow::reusable(move || walk_unit(items().into_iter(), Arc::clone(&body)))
    }

    /// Check a lazy guard before each iteration and create a fresh body only
    /// when it succeeds. Failures and cancellation stop further iterations.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `guard` (`impl Fn() -> bool + Send + Sync + 'static`): The guard supplied to this operation.
    /// - `body` (`impl Fn() -> Self + Send + Sync + 'static`): Application callback or effect executed inside the owning scope.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn while_loop(
        guard: impl Fn() -> bool + Send + Sync + 'static,
        body: impl Fn() -> Self + Send + Sync + 'static,
    ) -> Self {
        let step = Arc::new(move |()| {
            if guard() {
                body().map(|()| ControlFlow::Continue(()))
            } else {
                Effect::succeed(ControlFlow::Break(()))
            }
        });
        workflow::reusable(move || iterate((), Arc::clone(&step)))
    }
}

///
/// # Type parameters
/// - `I`: Workflow or codec input type. Additional bound: `Iterator + Send + 'static`. Additional bound: `:Item: Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `Fn(I::Item) -> Effect<(), E, R> + Send + Sync + 'static`.
///
/// # Parameters
/// - `items` (`I`): The items supplied to this operation.
/// - `body` (`Arc<F>`): Application callback or effect executed inside the owning scope.
///
/// # Returns
/// Type: `Workflow<(), E, R>`.
/// Returns `Workflow<(), E, R>`.
fn walk_unit<I, E, R, F>(mut items: I, body: Arc<F>) -> Workflow<(), E, R>
where
    I: Iterator + Send + 'static,
    I::Item: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(I::Item) -> Effect<(), E, R> + Send + Sync + 'static,
{
    items.next().map_or_else(
        || workflow::success(()),
        |item| workflow::bind(body(item), move |()| walk_unit(items, body)),
    )
}

///
/// # Type parameters
/// - `S`: State or store value type. Additional bound: `Send + 'static`.
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `Fn(S) -> Effect<ControlFlow<A, S>, E, R> + Send + Sync + 'static`.
///
/// # Parameters
/// - `state` (`S`): Current or replacement state owned by this operation.
/// - `step` (`Arc<F>`): The step supplied to this operation.
///
/// # Returns
/// Type: `Workflow<A, E, R>`.
/// Returns `Workflow<A, E, R>`.
fn iterate<S, A, E, R, F>(state: S, step: Arc<F>) -> Workflow<A, E, R>
where
    S: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(S) -> Effect<ControlFlow<A, S>, E, R> + Send + Sync + 'static,
{
    let program = step(state);
    workflow::bind(program, move |next| match next {
        ControlFlow::Continue(state) => iterate(state, step),
        ControlFlow::Break(value) => workflow::success(value),
    })
}

///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `programs` (`std::vec::IntoIter<Effect<A, E, R>>`): The programs supplied to this operation.
/// - `values` (`Vec<A>`): Owned values processed in their declared order.
///
/// # Returns
/// Type: `Workflow<Vec<A>, E, R>`.
/// Returns `Workflow<Vec<A>, E, R>`.
fn collect<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    mut programs: std::vec::IntoIter<Effect<A, E, R>>,
    mut values: Vec<A>,
) -> Workflow<Vec<A>, E, R> {
    match programs.next() {
        Some(program) => workflow::bind(program, move |value| {
            values.push(value);
            collect(programs, values)
        }),
        None => workflow::success(values),
    }
}

///
/// # Type parameters
/// - `T`: Bounds: `Send + 'static`.
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `Fn(T) -> Effect<A, E, R> + Send + Sync + 'static`.
///
/// # Parameters
/// - `input` (`std::vec::IntoIter<T>`): Owned input decoded or consumed by this operation.
/// - `transform` (`Arc<F>`): Callback applied to the selected value or error.
/// - `values` (`Vec<A>`): Owned values processed in their declared order.
///
/// # Returns
/// Type: `Workflow<Vec<A>, E, R>`.
/// Returns `Workflow<Vec<A>, E, R>`.
fn traverse<T: Send + 'static, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, F>(
    mut input: std::vec::IntoIter<T>,
    transform: Arc<F>,
    mut values: Vec<A>,
) -> Workflow<Vec<A>, E, R>
where
    F: Fn(T) -> Effect<A, E, R> + Send + Sync + 'static,
{
    match input.next() {
        Some(value) => {
            let program = transform(value);
            workflow::bind(program, move |value| {
                values.push(value);
                traverse(input, transform, values)
            })
        }
        None => workflow::success(values),
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Effect<A, E, R> {
    /// An explicitly consumed callback for owned captures. Construct inside a
    /// reusable effect! factory to get fresh inputs on each application run.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce() -> A + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn sync_once(callback: impl FnOnce() -> A + Send + 'static) -> Self {
        Self::try_sync_once(move || Ok::<A, !>(callback()), |never| match never {})
    }
    /// Consume a synchronous fallible callback exactly once, allowing owned non-Clone captures.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `X`: Source error type mapped into the declared error channel.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce() -> Result<A, X> + Send + 'static`): The callback invoked by this operation.
    /// - `on_error` (`impl FnOnce(X) -> E + Send + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_sync_once<X>(
        callback: impl FnOnce() -> Result<A, X> + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        Self::sync_exit_once(move || match callback() {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(on_error(error)),
        })
    }
    /// Consume a synchronous callback once, preserving its complete typed outcome.
    /// Panics become defects at the same boundary as other synchronous callbacks.
    pub fn sync_exit_once(callback: impl FnOnce() -> Exit<A, E> + Send + 'static) -> Self {
        let candidate = std::sync::Mutex::new(Some(callback));
        Self::ready(move |_, _| {
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            candidate.map_or_else(
                || Exit::Die(Defect::from(LibraryDefect::SyncCallbackConsumed)),
                |callback| callback(),
            )
        })
    }
    /// Move a stored Rust `Result` into one execution without cloning its payload.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `value` (`Result<A, E>`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_result_once(value: Result<A, E>) -> Self {
        Self::try_sync_once(move || value, |error| error)
    }
    /// Move a stored `Option` into one execution without cloning its payload.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `value` (`Option<A>`): Value read, transformed, encoded, or stored by this operation.
    /// - `on_none` (`impl FnOnce() -> E + Send + 'static`): The on none supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_option_once(
        value: Option<A>,
        on_none: impl FnOnce() -> E + Send + 'static,
    ) -> Self {
        Self::try_sync_once(move || value.ok_or_else(on_none), |error| error)
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Effect<A, E, R> {
    /// Create a future on each run with access to that run’s borrowed environment.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `F`: Bounds: `Future<Output = A> + Send + 'static`.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn(Arc<R>, Cancellation) -> F + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_future_with_env<F: Future<Output = A> + Send + 'static>(
        factory: impl Fn(Arc<R>, Cancellation) -> F + Send + Sync + 'static,
    ) -> Self {
        Self::try_future_with_env(
            move |env, cancellation| {
                let future = factory(env, cancellation);
                async move { Ok::<A, !>(future.await) }
            },
            |never| match never {},
        )
    }
    /// Create a fallible future on each run using its environment and cancellation token.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `X`: Bounds: `Send + 'static`.
    /// - `F`: Bounds: `Future<Output = Result<A, X>> + Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn(Arc<R>, Cancellation) -> F + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    /// - `on_error` (`impl Fn(X) -> E + Send + Sync + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_future_with_env<
        X: Send + 'static,
        F: Future<Output = Result<A, X>> + Send + 'static,
    >(
        factory: impl Fn(Arc<R>, Cancellation) -> F + Send + Sync + 'static,
        on_error: impl Fn(X) -> E + Send + Sync + 'static,
    ) -> Self {
        // Both callbacks are retained together by the recipe and each pending
        // invocation. Share one allocation rather than two independent controls.
        let callbacks = Arc::new((factory, on_error));
        Self::new(move |env, context, finish| {
            let callbacks = Arc::clone(&callbacks);
            Step::suspended(Box::pin(async move {
                let outcome = AssertUnwindSafe(async {
                    match (callbacks.0)(Arc::clone(&env), context.cancellation).await {
                        Ok(value) => Exit::Success(value),
                        Err(error) => Exit::Fail((callbacks.1)(error)),
                    }
                })
                .catch_unwind()
                .await
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        })
    }
    /// Move one future into a single execution, allowing owned non-Clone captures.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `F`: Bounds: `Future<Output = A> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl FnOnce(Cancellation) -> F + Send + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_future_once<F: Future<Output = A> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
    ) -> Self {
        Self::try_future_once(
            move |cancel| {
                let future = factory(cancel);
                async move { Ok::<A, !>(future.await) }
            },
            |never| match never {},
        )
    }
    /// Move one fallible future into a single execution and map its typed error.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `X`: Bounds: `Send + 'static`.
    /// - `F`: Bounds: `Future<Output = Result<A, X>> + Send + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `factory` (`impl FnOnce(Cancellation) -> F + Send + 'static`): Factory invoked to create fresh data for an execution.
    /// - `on_error` (`impl FnOnce(X) -> E + Send + 'static`): Callback that maps a source error into the declared error type.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_future_once<X: Send + 'static, F: Future<Output = Result<A, X>> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
        on_error: impl FnOnce(X) -> E + Send + 'static,
    ) -> Self {
        let candidate = std::sync::Mutex::new(Some((factory, on_error)));
        Self::new(move |_, context, finish| {
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            match candidate {
                Some((factory, on_error)) => Step::suspended(Box::pin(async move {
                    let outcome = AssertUnwindSafe(async {
                        match factory(context.cancellation).await {
                            Ok(value) => Exit::Success(value),
                            Err(error) => Exit::Fail(on_error(error)),
                        }
                    })
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    runtime::finish(finish, outcome)
                })),
                None => runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::FutureFactoryConsumed)),
                ),
            }
        })
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Effect<A, E, R> {
    /// Transfer one full owned outcome into execution without cloning errors or cleanup failures; repeated execution yields the consumed-outcome defect.
    #[doc(hidden)]
    pub fn from_exit_once(outcome: Exit<A, E>) -> Self {
        let pending = std::sync::Mutex::new(Some(outcome));
        Self::new(move |_, _, finish| {
            let outcome = pending
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
                .unwrap_or_else(|| Exit::Die(Defect::from(LibraryDefect::WorkflowConsumed)));
            runtime::finish(finish, outcome)
        })
    }
}
