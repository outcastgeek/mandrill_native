//! Row programs decode owned native rows without an intermediate JSON representation.
//!
//! `SQLx` owns each returned row. Programs share that row's owner while reading cells;
//! strings/blobs are decoded into the caller's requested native owned Rust type,
//! rather than cloning the whole row or retaining a borrowed cell in a static Effect.

use crate::RowError;
use crate::{codec, effect_from_result, effect_provide_some, effect_sync, effect_try_sync};
#[cfg(test)]
use crate::{effect_future, effect_scope};
use effect::{Codec, Effect, Exit, NativeContext, PureCodec};
use sqlx::{Decode, Row, Turso, TursoRow, Type, ValueRef};
use std::{future::Future, marker::PhantomData, ops::ControlFlow, pin::Pin, sync::Arc};

/// Prepared ownership and invocation for effectful row programs.
mod prepared;
use effect::memory::{ErasedSharedFrame, MemoryError, PreparedMemory, RegionId, SharedFrameValue};
use prepared::{RegionalProgram, RegionalRun};

pub use crate::column_identity::ColumnKey;

/// Native cell codec retaining Effect's existing structured validation and environment.
/// T is a `SQLx` Type/Decode representation, never a JSON DOM conversion.
#[must_use]
pub struct CellCodec<A: Send + 'static, T: Send + 'static, R: Send + Sync + 'static = ()> {
    /// Decode the one moved native Rust cell through the existing schema engine.
    codec: Codec<A, T, R, ()>,
}
impl<A: Send + 'static, T: Send + 'static, R: Send + Sync + 'static> Clone for CellCodec<A, T, R> {
    /// Share codec configuration while native cells and domain values still move once.
    fn clone(&self) -> Self {
        Self {
            codec: self.codec.clone(),
        }
    }
}
impl<A: Send + 'static, T: Send + 'static, R: Send + Sync + 'static> CellCodec<A, T, R> {
    /// Adapt an existing effectful native representation codec; validation may select services in R.
    pub const fn new(codec: Codec<A, T, R, ()>) -> Self {
        Self { codec }
    }
    /// Adapt a pure native-cell codec to the selected R without adding an environment requirement.
    pub fn pure(codec: impl std::borrow::Borrow<PureCodec<A, T>>) -> Self {
        let codec: &PureCodec<A, T> = std::borrow::Borrow::borrow(&codec);
        Self::new(codec.into_effect())
    }
    /// Encode one moved domain value to its native binding representation lazily.
    /// Bind this Effect explicitly before `param`/`value`/`set`; construction never
    /// invokes the codec or invents a `SQLx` Type implementation for a foreign type.
    pub fn encode_once(&self, value: A) -> Effect<T, effect::SchemaIssue, R> {
        effect_provide_some! { program: self.codec.encode_once(value), project: |_: &R| (), }
    }
}

/// Pending typed read; the callback and its future remain concrete and lazy.
/// Constructing or abandoning an unpolled step does not invoke user callbacks.
#[must_use]
pub struct RowRead<A: Send + 'static, R: Send + Sync + 'static, F> {
    /// Concrete execution-local callback and captures, never a boxed cell copy.
    read: F,
    /// Generic environment/output relationship carried without storing an extra payload.
    marker: PhantomData<fn() -> (A, R)>,
}
/// Read a required named or ordinal cell through a native schema codec.
pub fn column<A, T, R>(
    key: impl Into<ColumnKey>,
    codec: CellCodec<A, T, R>,
) -> impl RowStep<R, Output = A>
where
    A: Send + 'static,
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    let key = key.into();
    RowRead {
        read: move |row: SharedFrameValue<TursoRow>, env: Arc<R>, context: NativeContext| async move {
            let (index, key) = match key.index(row.value()) {
                Ok(index) => index,
                Err(key) => return Exit::Fail(RowError::MissingColumn(key)),
            };
            match row.value().try_get_raw(index) {
                Ok(value) if value.is_null() => {
                    return Exit::Fail(RowError::NullColumn(key));
                }
                Err(source) => {
                    return Exit::Fail(RowError::Native {
                        column: key,
                        source,
                    });
                }
                Ok(_) => {}
            }
            match row.value().try_get::<T, _>(index) {
                Ok(value) => {
                    let result = effect::effect! {
                        run_in_context; context: context,
                        program: codec.codec.decode_once(value), environment: env,
                    }
                    .await;
                    result.map_error(|issue| match key.try_clone() {
                        Ok(column) => RowError::Schema { column, issue },
                        Err(error) => RowError::Memory(error),
                    })
                }
                Err(source) => Exit::Fail(RowError::Native {
                    column: key,
                    source,
                }),
            }
        },
        marker: PhantomData::<fn() -> (A, R)>,
    }
}
/// Read SQL `NULL` as `None`; missing rows/columns and native type errors still fail.
pub fn optional_column<A, T, R>(
    key: impl Into<ColumnKey>,
    codec: CellCodec<A, T, R>,
) -> impl RowStep<R, Output = Option<A>>
where
    A: Send + 'static,
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    let key = key.into();
    RowRead {
        read: move |row: SharedFrameValue<TursoRow>, env: Arc<R>, context: NativeContext| async move {
            let (index, key) = match key.index(row.value()) {
                Ok(index) => index,
                Err(key) => return Exit::Fail(RowError::MissingColumn(key)),
            };
            match row.value().try_get_raw(index) {
                Ok(value) if value.is_null() => return Exit::Success(None),
                Err(source) => {
                    return Exit::Fail(RowError::Native {
                        column: key,
                        source,
                    });
                }
                Ok(_) => {}
            }
            match row.value().try_get::<T, _>(index) {
                Ok(value) => {
                    let result = effect::effect! {
                        run_in_context; context: context,
                        program: codec.codec.decode_once(value), environment: env,
                    }
                    .await;
                    match result
                        .map_error(|issue| match key.try_clone() {
                            Ok(column) => RowError::Schema { column, issue },
                            Err(error) => RowError::Memory(error),
                        })
                        .into_failure()
                    {
                        Ok(value) => Exit::Success(Some(value)),
                        Err(exit) => exit,
                    }
                }
                Err(source) => Exit::Fail(RowError::Native {
                    column: key,
                    source,
                }),
            }
        },
        marker: PhantomData::<fn() -> (Option<A>, R)>,
    }
}
#[expect(clippy::result_large_err, reason = "retains the native SQL row error")]
/// Reject nulls before native decoding and retain the original column identity on failure.
fn decode_native<T>(row: &TursoRow, index: usize, key: ColumnKey) -> Result<T, RowError>
where
    T: Type<Turso> + for<'a> Decode<'a, Turso>,
{
    match row.try_get_raw(index) {
        Ok(value) if value.is_null() => return Err(RowError::NullColumn(key)),
        Err(source) => {
            return Err(RowError::Native {
                column: key,
                source,
            });
        }
        Ok(_) => {}
    }
    match row.try_get(index) {
        Ok(value) => Ok(value),
        Err(source) => Err(RowError::Native {
            column: key,
            source,
        }),
    }
}

/// Decode a required named cell directly from the admitted native row.
#[expect(clippy::result_large_err, reason = "retains the native SQL row error")]
///
/// # Errors
/// Returns a missing-column, native type compatibility, or cell decode error.
pub fn native_column_ref<T>(row: &TursoRow, key: impl Into<ColumnKey>) -> Result<T, RowError>
where
    T: Type<Turso> + for<'a> Decode<'a, Turso>,
{
    let key = key.into();
    let (index, key) = key.index(row).map_err(RowError::MissingColumn)?;
    decode_native(row, index, key)
}

/// Decode a native Rust cell without a schema conversion; `SQLx` retains native type checks.
pub fn native_column<T, R>(key: impl Into<ColumnKey>) -> impl RowStep<R, Output = T>
where
    T: Send + 'static + Type<Turso> + for<'a> Decode<'a, Turso>,
    R: Send + Sync + 'static,
{
    let key = key.into();
    RowRead {
        read: move |row: SharedFrameValue<TursoRow>, _: Arc<R>, _: NativeContext| async move {
            let (index, key) = match key.index(row.value()) {
                Ok(index) => index,
                Err(key) => return Exit::Fail(RowError::MissingColumn(key)),
            };
            match decode_native(row.value(), index, key) {
                Ok(value) => Exit::Success(value),
                Err(error) => Exit::Fail(error),
            }
        },
        marker: PhantomData::<fn() -> (T, R)>,
    }
}

/// One live row-program invocation, carrying the original application environment/context.
pub struct RowContext<R> {
    /// Owned native row retained for this decoder only.
    row: SharedFrameValue<TursoRow>,
    /// Application capabilities selected by the original Effect execution.
    env: Arc<R>,
    /// Existing interpreter context; no nested runtime is created.
    context: NativeContext,
    /// Core resource owner for effectful per-row validation bindings.
    scope: RowScope,
}
/// Finalizer registration authority for the active prepared row scope.
enum RowScope {
    #[cfg(test)]
    /// Use the ordinary scope in fixture row programs.
    Ordinary(
        /// The owned ordinary scope for registering fixtures' cleanup work.
        effect::Scope<RowError>,
    ),
    /// Use the explicitly admitted prepared scope.
    Prepared(
        /// The scope retaining backing for row-program finalizers.
        effect::PreparedScope<RowError>,
    ),
}
#[cfg(test)]
impl RowScope {
    /// Retain existing scope ownership for a test row context through its original backend.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(scope) => scope.try_clone().map(Self::Ordinary),
            Self::Prepared(scope) => scope.try_clone().map(Self::Prepared),
        }
    }
}
/// Binding accepted within a row program: native reads or explicitly typed Effects.
pub trait RowStep<R: Send + Sync + 'static>: Send {
    /// Moved result of this read/validation step.
    type Output: Send + 'static;
    /// Evaluate while retaining the owned native row and original environment.
    fn evaluate(
        self,
        context: &RowContext<R>,
    ) -> impl Future<Output = Exit<Self::Output, RowError>> + Send + '_;
}
impl<A, R, F, Fut> RowStep<R> for RowRead<A, R, F>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: FnOnce(SharedFrameValue<TursoRow>, Arc<R>, NativeContext) -> Fut + Send + 'static,
    Fut: Future<Output = Exit<A, RowError>> + Send + 'static,
{
    type Output = A;
    async fn evaluate(self, context: &RowContext<R>) -> Exit<A, RowError> {
        let row = match context.row.try_clone() {
            Ok(row) => row,
            Err(error) => return Exit::Fail(RowError::Memory(error)),
        };
        let native = match context.context.try_clone() {
            Ok(native) => native,
            Err(error) => return Exit::Fail(RowError::Memory(error)),
        };
        (self.read)(row, context.env.clone(), native).await
    }
}
impl<A: Send + 'static, R: Send + Sync + 'static> RowStep<R> for Effect<A, RowError, R> {
    /// Typed validation output.
    type Output = A;
    /// Reuse the existing Effect interpreter for effectful validation.
    fn evaluate(
        self,
        context: &RowContext<R>,
    ) -> impl Future<Output = Exit<A, RowError>> + Send + '_ {
        effect::effect! { run_in_context; context: context.context, program: self, environment: context.env.clone(), }
    }
}
impl<T: Send + Sync + 'static, R: Send + Sync + 'static> RowStep<R>
    for effect::ResourceBinding<T, RowError, R>
{
    /// Core resource access remains fenced to this row's validation scope.
    type Output = effect::ResourceValue<T>;
    /// Ordinary bindings preserve `ResourceValue` output under regional scope
    /// admission. Concrete stored cleanup futures reserve their complete release
    /// working set before acquisition.
    async fn evaluate(self, context: &RowContext<R>) -> Exit<Self::Output, RowError> {
        #[cfg(test)]
        use effect::__private::AsyncBindable;
        match &context.scope {
            #[cfg(test)]
            RowScope::Ordinary(scope) => {
                let scope = match scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => return Exit::Fail(RowError::Memory(error)),
                };
                effect::effect! {
                    run_in_context; context: context.context,
                    program: self.into_scoped_effect(scope),
                    environment: context.env.clone(),
                }
                .await
            }
            RowScope::Prepared(scope) => {
                let scope = match scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => return Exit::Fail(RowError::Memory(error)),
                };
                self.run_scoped_in_context(
                    scope,
                    context.context.clone(),
                    context.env.clone(),
                    RowError::Memory,
                )
                .await
            }
        }
    }
}
impl<T, R, F, M> RowStep<R> for effect::PreparedResourceBinding<T, RowError, R, F, M>
where
    T: Send + Sync + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, effect::PrimaryOutcomeRef<'a, RowError>) -> effect::Release<RowError, R>
        + Send
        + Sync
        + 'static,
    M: Fn(MemoryError) -> RowError + Send + Sync + 'static,
{
    type Output = effect::PreparedResourceValue<T>;
    async fn evaluate(self, context: &RowContext<R>) -> Exit<Self::Output, RowError> {
        let scope = match &context.scope {
            RowScope::Prepared(scope) => match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return Exit::Fail(RowError::Memory(error)),
            },
            #[cfg(test)]
            RowScope::Ordinary(_) => {
                return Exit::Fail(RowError::Memory(MemoryError::UnsupportedRunContract));
            }
        };
        self.run_in_context(scope, context.context.clone(), context.env.clone())
            .await
    }
}
impl<T, R, F, P, M> RowStep<R> for effect::PreparedFutureResourceBinding<T, RowError, R, F, P, M>
where
    T: Send + Sync + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, effect::PrimaryOutcomeRef<'a, RowError>, Arc<R>, NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), RowError>> + Send + 'static,
    M: Fn(MemoryError) -> RowError + Send + Sync + 'static,
{
    type Output = effect::PreparedResourceValue<T>;
    async fn evaluate(self, context: &RowContext<R>) -> Exit<Self::Output, RowError> {
        let scope = match &context.scope {
            RowScope::Prepared(scope) => match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => return Exit::Fail(RowError::Memory(error)),
            },
            #[cfg(test)]
            RowScope::Ordinary(_) => {
                return Exit::Fail(RowError::Memory(MemoryError::UnsupportedRunContract));
            }
        };
        self.run_in_context(scope, context.context.clone(), context.env.clone())
            .await
    }
}
impl<R: Send + Sync + 'static> RowContext<R> {
    /// Bind one native read or Effect validation, retaining all failure channels.
    /// Failure and interruption move their complete owned exit without boxing.
    ///
    /// Breaks with interruption or a memory refusal before the step runs, or the step's non-success exit.
    pub async fn bind<S: RowStep<R>, A: Send + 'static>(
        &self,
        step: S,
    ) -> ControlFlow<Exit<A, RowError>, S::Output> {
        let cancellation = match self.context.cancellation() {
            Ok(cancellation) => cancellation,
            Err(error) => return ControlFlow::Break(Exit::Fail(RowError::Memory(error))),
        };
        if cancellation.is_requested() {
            return ControlFlow::Break(Exit::Interrupted);
        }
        match step.evaluate(self).await.into_failure() {
            Ok(value) => ControlFlow::Continue(value),
            Err(exit) => ControlFlow::Break(exit),
        }
    }
    /// Observe cooperative cancellation between row-program loop iterations.
    /// Interruption returns its owned exit without allocating a carrier.
    ///
    /// Breaks with interruption if cancellation is requested, or a memory error if the admitted context cannot be borrowed.
    pub fn cooperate<A: Send + 'static>(
        &self,
    ) -> impl Future<Output = ControlFlow<Exit<A, RowError>>> + Send + '_ {
        futures_util::FutureExt::map(std::future::ready(self), |context| {
            let cancellation = match context.context.cancellation() {
                Ok(cancellation) => cancellation,
                Err(error) => return ControlFlow::Break(Exit::Fail(RowError::Memory(error))),
            };
            if cancellation.is_requested() {
                ControlFlow::Break(Exit::Interrupted)
            } else {
                ControlFlow::Continue(())
            }
        })
    }
}
/// Function pointer decoding a borrowed row without environment access.
type PlainProjection<A> = fn(&TursoRow) -> Result<A, RowError>;
/// Function pointer decoding a borrowed row with the caller's environment.
type EnvProjection<A, R> = fn(&TursoRow, &R) -> Result<A, RowError>;
/// Captured callback decoding borrowed rows without retaining the row reference.
type CapturedPlainCallback<A> = dyn Fn(&TursoRow) -> Result<A, RowError> + Send + Sync + 'static;
/// Captured callback decoding borrowed rows with a borrowed environment.
type CapturedCallback<A, R> = dyn Fn(&TursoRow, &R) -> Result<A, RowError> + Send + Sync + 'static;
/// Resolver borrowing a plain callback from its type-erased prepared capture owner.
type CapturedPlainProjection<A> =
    for<'a> fn(&'a ErasedSharedFrame) -> Option<&'a CapturedPlainCallback<A>>;
/// Resolver borrowing an environment-aware callback from its prepared capture owner.
type CapturedProjection<A, R> =
    for<'a> fn(&'a ErasedSharedFrame) -> Option<&'a CapturedCallback<A, R>>;
/// Borrowed-row decode dispatch, distinguishing function pointers and retained captured callbacks.
enum Projection<A, R> {
    /// Require the decoder to run through the effectful row program path.
    None,
    /// Decode using a stateless function without an environment argument.
    Plain(
        /// The plain native row projection function.
        PlainProjection<A>,
    ),
    /// Decode using a stateless function receiving the borrowed environment.
    Environment(
        /// The environment-aware native row projection function.
        EnvProjection<A, R>,
    ),
    /// Borrow captured decoder state from the retained regional frame.
    CapturedPlain(
        /// Resolver exposing the captured plain projection.
        CapturedPlainProjection<A>,
    ),
    /// Borrow captured decoder state and use the caller environment.
    CapturedEnvironment(
        /// Resolver exposing the captured environment-aware projection.
        CapturedProjection<A, R>,
    ),
}
impl<A, R> Copy for Projection<A, R> {}
impl<A, R> Clone for Projection<A, R> {
    fn clone(&self) -> Self {
        *self
    }
}
/// Concrete callback payload stored inside a prepared type-erased shared frame.
struct ProjectionBackend<F>(
    /// The projection closure stored inside the retained frame.
    F,
);

/// Reusable native row decoder. Static projections carry only function pointers;
/// captured projections and async programs retain explicitly selected regional owners.
#[must_use]
pub struct RowDecoder<A: Send + 'static, R: Send + Sync + 'static = ()> {
    /// Optional regional program for scoped asynchronous row execution.
    program: Option<RegionalProgram<A, R>>,
    /// Borrowed-row decoder dispatch selected at preparation.
    projection: Projection<A, R>,
    /// Retained type-erased frame owning captured projection state.
    capture: Option<ErasedSharedFrame>,
}
/// Pollable prepared row run or a one-time admission refusal awaiting conversion to an exit.
enum RowInvocation<A: Send + 'static> {
    /// Poll the admitted regional row program to completion.
    Program(
        /// The regional run owning the active row program state.
        RegionalRun<A>,
    ),
    /// Yield the captured admission error at the next poll.
    Refused(
        /// The admission failure consumed when it becomes an effect exit.
        Option<RowError>,
    ),
}
impl<A: Send + 'static> Unpin for RowInvocation<A> {}
impl<A: Send + 'static> Future for RowInvocation<A> {
    type Output = Exit<A, RowError>;
    fn poll(
        self: Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        match self.get_mut() {
            Self::Program(program) => Pin::new(program).poll(cx),
            Self::Refused(error) => {
                std::task::Poll::Ready(Exit::Fail(error.take().unwrap_or(RowError::InvalidDecoder)))
            }
        }
    }
}
impl<A: Send + 'static, R: Send + Sync + 'static> RowDecoder<A, R> {
    /// Provision exact factory, pending-future, driver/footer and completion slots
    /// in the caller's selected region before sealing. Zero runs is valid and
    /// refuses before invoking the factory. The borrowed execution capability
    /// retains caller-selected scope and work/cleanup pools independently of
    /// run capacity. Captured pointees remain caller-owned.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare the decoder program and execution storage.
    pub fn from_program<F, P>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        runs: usize,
        execution: &effect::PreparedScopedExecution<RowError>,
        factory: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(RowContext<R>) -> P + Send + Sync + 'static,
        P: Future<Output = Result<A, Exit<A, RowError>>> + Send + 'static,
    {
        Ok(Self {
            program: Some(RegionalProgram::prepare(
                memory, region, runs, execution, factory,
            )?),
            projection: Projection::None,
            capture: None,
        })
    }
    /// Retain selected regional ownership with typed refusal; no callback/payload copy.
    ///
    /// # Errors
    /// Returns a retention error if the program or captured projection cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            program: self
                .program
                .as_ref()
                .map(RegionalProgram::try_clone)
                .transpose()?,
            projection: self.projection,
            capture: self
                .capture
                .as_ref()
                .map(ErasedSharedFrame::try_clone)
                .transpose()?,
        })
    }
    /// A noncapturing native projection needs no dynamic descriptor storage.
    pub fn pure(project: PlainProjection<A>) -> Self {
        Self {
            program: None,
            projection: Projection::Plain(project),
            capture: None,
        }
    }
    /// A noncapturing environment projection needs no dynamic descriptor storage.
    pub fn pure_with_env(project: EnvProjection<A, R>) -> Self {
        Self {
            program: None,
            projection: Projection::Environment(project),
            capture: None,
        }
    }
    /// Store captured native projection code and captures in one regional frame.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot allocate the captured projection frame.
    pub fn pure_in<F>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        project: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(&TursoRow) -> Result<A, RowError> + Send + Sync + 'static,
    {
        /// Borrow the plain callback from the frame only when the retained concrete type matches.
        fn resolve<A, F>(owner: &ErasedSharedFrame) -> Option<&CapturedPlainCallback<A>>
        where
            F: Fn(&TursoRow) -> Result<A, RowError> + Send + Sync + 'static,
        {
            owner
                .downcast_ref::<ProjectionBackend<F>>()
                .map(|backend| &backend.0 as &CapturedPlainCallback<A>)
        }
        let frames = memory.frames(region, 1, std::alloc::Layout::new::<ProjectionBackend<F>>())?;
        let capture = frames
            .reserve::<ProjectionBackend<F>>()?
            .initialize_shared(ProjectionBackend(project))
            .into_erased();
        Ok(Self {
            program: None,
            projection: Projection::CapturedPlain(resolve::<A, F>),
            capture: Some(capture),
        })
    }
    /// Store captured environment projection code in one checked regional owner.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot allocate the captured projection frame.
    pub fn pure_with_env_in<F>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        project: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(&TursoRow, &R) -> Result<A, RowError> + Send + Sync + 'static,
    {
        /// Borrow the environment-aware callback when the retained frame contains the expected closure.
        fn resolve<A, R, F>(owner: &ErasedSharedFrame) -> Option<&CapturedCallback<A, R>>
        where
            F: Fn(&TursoRow, &R) -> Result<A, RowError> + Send + Sync + 'static,
        {
            owner
                .downcast_ref::<ProjectionBackend<F>>()
                .map(|backend| &backend.0 as &CapturedCallback<A, R>)
        }
        let frames = memory.frames(region, 1, std::alloc::Layout::new::<ProjectionBackend<F>>())?;
        let capture = frames
            .reserve::<ProjectionBackend<F>>()?
            .initialize_shared(ProjectionBackend(project))
            .into_erased();
        Ok(Self {
            program: None,
            projection: Projection::CapturedEnvironment(resolve::<A, R, F>),
            capture: Some(capture),
        })
    }
    #[must_use]
    /// Report whether decoding can borrow a row without requiring an environment.
    pub const fn has_borrowed_decoder(&self) -> bool {
        matches!(
            self.projection,
            Projection::Plain(_) | Projection::CapturedPlain(_)
        )
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned native row error"
    )]
    ///
    /// # Errors
    /// Returns the projection's decode error, `MissingBorrowedDecoder` for an unsupported projection, or `InvalidDecoder` for missing captured state.
    pub fn decode_ref(&self, row: &TursoRow) -> Result<A, RowError> {
        match self.projection {
            Projection::Plain(project) => project(row),
            Projection::CapturedPlain(resolve) => {
                let project = resolve(self.capture.as_ref().ok_or(RowError::InvalidDecoder)?)
                    .ok_or(RowError::InvalidDecoder)?;
                project(row)
            }
            Projection::None | Projection::Environment(_) | Projection::CapturedEnvironment(_) => {
                Err(RowError::MissingBorrowedDecoder)
            }
        }
    }
    #[must_use]
    /// Report whether any borrowed-row projection is available, including environment-aware ones.
    pub const fn has_borrowed_decoder_with_env(&self) -> bool {
        !matches!(self.projection, Projection::None)
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the owned native row error"
    )]
    ///
    /// # Errors
    /// Returns the projection's decode error, `MissingBorrowedDecoder` when no projection exists, or `InvalidDecoder` for missing captured state.
    pub fn decode_ref_with_env(&self, row: &TursoRow, env: &R) -> Result<A, RowError> {
        match self.projection {
            Projection::Plain(project) => project(row),
            Projection::Environment(project) => project(row, env),
            Projection::CapturedPlain(resolve) => {
                let project = resolve(self.capture.as_ref().ok_or(RowError::InvalidDecoder)?)
                    .ok_or(RowError::InvalidDecoder)?;
                project(row)
            }
            Projection::CapturedEnvironment(resolve) => {
                let project = resolve(self.capture.as_ref().ok_or(RowError::InvalidDecoder)?)
                    .ok_or(RowError::InvalidDecoder)?;
                project(row, env)
            }
            Projection::None => Err(RowError::MissingBorrowedDecoder),
        }
    }
    #[cfg(test)]
    /// Start the prepared row program and translate admission failure into the row error channel.
    fn start(&self, context: RowContext<R>) -> Result<RowInvocation<A>, RowError> {
        self.program
            .as_ref()
            .ok_or(RowError::MissingBorrowedDecoder)?
            .start(context)
            .map(RowInvocation::Program)
            .map_err(|error| error.into_row_error())
    }
    /// Preserve the original row/environment/context and the per-row resource scope.
    pub async fn decode(
        &self,
        row: TursoRow,
        env: Arc<R>,
        context: NativeContext,
    ) -> Exit<A, RowError> {
        let Some(program) = &self.program else {
            return context.run_sync_exit(|| match self.decode_ref_with_env(&row, &env) {
                Ok(value) => Exit::Success(value),
                Err(error) => Exit::Fail(error),
            });
        };
        let row = match program.own_row(row) {
            Ok(row) => row,
            Err(error) => return Exit::Fail(error.into_row_error()),
        };
        let execution = match program.execution() {
            Ok(execution) => execution,
            Err(error) => return Exit::Fail(error.into_row_error()),
        };
        let program = match program.try_clone() {
            Ok(program) => program,
            Err(error) => return Exit::Fail(RowError::Memory(error)),
        };
        context
            .run_scoped(
                execution,
                RowError::Memory,
                move |scope, context| match program.start(RowContext {
                    row,
                    env,
                    context,
                    scope: RowScope::Prepared(scope),
                }) {
                    Ok(run) => RowInvocation::Program(run),
                    Err(error) => RowInvocation::Refused(Some(error.into_row_error())),
                },
            )
            .await
    }
}

/// Defer a native refinement, retaining a structured issue rather than coercing it into absence.
pub fn refine<A: Send + 'static, R: Send + Sync + 'static>(
    value: A,
    check: impl FnOnce(&A) -> Result<(), effect::SchemaIssue> + Send + 'static,
    column: impl Into<ColumnKey>,
) -> impl RowStep<R, Output = A> {
    let column = column.into();
    RowRead {
        read: move |_: SharedFrameValue<TursoRow>, _: Arc<R>, _: NativeContext| async move {
            match check(&value) {
                Ok(()) => Exit::Success(value),
                Err(issue) => Exit::Fail(RowError::Schema { column, issue }),
            }
        },
        marker: PhantomData::<fn() -> (A, R)>,
    }
}

impl<V: Send + 'static, R: Send + Sync + 'static> CellCodec<V, V, R> {
    /// Keep a native `SQLx` value in its Rust representation, moving both codec directions without Clone.
    pub fn identity() -> Self {
        Self::new(
            codec! { decode: |value| effect_sync! { once; body: move || value, }, encode: |value| effect_sync! { once; body: move || value, }, },
        )
    }
}
impl<R: Send + Sync + 'static> CellCodec<bool, i64, R> {
    /// Decode only `SQLite`/Turso boolean-domain integers 0 and 1; arbitrary nonzero integers fail.
    /// This stricter domain codec coexists with `SQLx`'s native permissive bool interoperability.
    pub fn boolean() -> Self {
        Self::new(codec! {
            decode: |value| effect_from_result! {
                once;
                result: match value {
                    0 => Ok(false),
                    1 => Ok(true),
                    _ => Err(effect::SchemaIssue::new(effect::SchemaIssueKind::OutOfRange)),
                },
            },
            encode: |value| effect_sync! { once; body: move || i64::from(value), },
        })
    }
}
impl<R: Send + Sync + 'static> CellCodec<f64, f64, R> {
    /// Reject non-finite native reals in both directions without accepting a string/JSON detour.
    pub fn finite_real() -> Self {
        Self::new(codec! {
            decode: |value: f64| effect_from_result! {
                once;
                result: if value.is_finite() {
                    Ok(value)
                } else {
                    Err(effect::SchemaIssue::new(effect::SchemaIssueKind::NonFinite))
                },
            },
            encode: |value: f64| effect_from_result! {
                once;
                result: if value.is_finite() {
                    Ok(value)
                } else {
                    Err(effect::SchemaIssue::new(effect::SchemaIssueKind::NonFinite))
                },
            },
        })
    }
}
impl<R: Send + Sync + 'static> CellCodec<effect::Decimal, String, R> {
    /// Decode invariant exact decimal text through the existing core Decimal representation.
    /// Grouping, exponent notation and non-finite text remain invalid; no numeric precision is lost.
    pub fn decimal_text() -> Self {
        Self::new(codec! {
        decode: |value: String| {
            effect_try_sync! {
                once; body: move || effect::Decimal::parse(&value), on_error: |_| {
                    effect::SchemaIssue::new(effect::SchemaIssueKind::InvalidValue {
                        code: "sql.decimal_text".into(),
                    })
                }, }
        }, encode: |value: effect::Decimal| effect_sync! { once; body: move || value.as_str().to_owned(), }, })
    }
}

/// Defer a typed consuming validator or projection within the live row owner.
/// An ordinary Result does not bind implicitly; this named adapter maps it explicitly to `RowError`.
pub fn validate<A: Send + 'static, B: Send + 'static, R: Send + Sync + 'static>(
    value: A,
    validator: impl FnOnce(A) -> Result<B, RowError> + Send + 'static,
) -> impl RowStep<R, Output = B> {
    RowRead {
        read: move |_: SharedFrameValue<TursoRow>, _: Arc<R>, _: NativeContext| async move {
            match validator(value) {
                Ok(value) => Exit::Success(value),
                Err(error) => Exit::Fail(error),
            }
        },
        marker: PhantomData::<fn() -> (B, R)>,
    }
}
/// Match native text ordinally against a nonempty unique domain choice list, moving its selected value.
///
/// Build the list per decoder invocation or supply explicit shared configuration/factories; no value Clone is required.
pub fn choice_text<A: Send + 'static, R: Send + Sync + 'static>(
    column: impl Into<String>,
    choices: Vec<(String, A)>,
    value: String,
) -> impl RowStep<R, Output = A> {
    let column = column.into();
    RowRead {
        read: move |_: SharedFrameValue<TursoRow>, _: Arc<R>, _: NativeContext| async move {
            if choices.is_empty()
                || choices.iter().enumerate().any(|(index, (name, _))| {
                    choices
                        .iter()
                        .take(index)
                        .any(|(previous, _)| previous == name)
                })
            {
                return Exit::Fail(RowError::InvalidDecoder);
            }
            match choices.into_iter().find(|(name, _)| name == &value) {
                Some((_, value)) => Exit::Success(value),
                None => Exit::Fail(RowError::Validation(format!("invalid choice for {column}"))),
            }
        },
        marker: PhantomData::<fn() -> (A, R)>,
    }
}

#[cfg(test)]
/// Regression tests for row invocation admission, ownership, and cleanup.
pub(crate) mod carrier_tests;
