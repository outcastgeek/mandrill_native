//! Selected service operations whose provider failures are mapped at their own typed boundary.

use crate::effect_scope_acquire;
use crate::internal::macro_future::MacroContext;
use crate::memory::{FramePool, MemoryError, MetadataLock, SharedFrameValue};
use crate::{Effect, EffectConstruction, Exit, ResourceBinding, ResourceValue, Scope};
use std::future::Future;
use std::marker::PhantomData;

type Operation<S, A, P, R> = fn(&S) -> Effect<A, P, R>;
type Release<T, P, R> = fn(T) -> Effect<(), P, R>;
type ResourceAdmission<T, C> = (Option<T>, Option<(C, C)>);

/// Provider operation bound once inside the selected body. The service DSL maps only this operation's provider error;
/// ordinary application Effects retain their own already-adapted error channel.
pub struct ServiceOperation<
    S,
    A: Send + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
    O = Operation<S, A, P, R>,
> {
    operation: O,
    signature: PhantomData<Operation<S, A, P, R>>,
}
impl<S, A, P, R> ServiceOperation<S, A, P, R>
where
    A: Send + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Describe a native receiver operation without selecting a runtime or invoking it.
    pub fn new<O>(operation: O) -> ServiceOperation<S, A, P, R, O>
    where
        O: FnOnce(&S) -> Effect<A, P, R> + Send + Sync + 'static,
    {
        ServiceOperation {
            operation,
            signature: PhantomData,
        }
    }

    /// Describe a synchronous native receiver Result. Invocation occurs when
    /// this operation is bound in a selected service body; the receiver is borrowed
    /// only during that call. Native errors map to P, and panics remain defects.
    /// The owned Result enters a one-shot Effect without requiring Clone on A/P.
    pub fn try_sync<X>(
        operation: impl Fn(&S) -> Result<A, X> + Send + Sync + 'static,
        on_error: impl Fn(X) -> P + Send + Sync + 'static,
    ) -> ServiceOperation<S, A, P, R, impl ServiceOperationFactory<S, A, P, R>> {
        ServiceOperation {
            operation: NativeSync {
                operation,
                on_error,
            },
            signature: PhantomData,
        }
    }

    /// Describe a native receiver Future factory. The factory borrows S when
    /// selected and returns a Send + 'static Future, so data needed after suspension
    /// must be owned by that Future. The existing Future owner controls cancellation;
    /// native errors map to P before the service body's application mapping.
    pub fn try_future<X: Send + 'static, F: Future<Output = Result<A, X>> + Send + 'static>(
        operation: impl Fn(&S) -> F + Send + Sync + 'static,
        on_error: impl Fn(X) -> P + Send + Sync + 'static,
    ) -> ServiceOperation<S, A, P, R, impl ServiceOperationFactory<S, A, P, R>> {
        ServiceOperation {
            operation: NativeFuture {
                operation,
                on_error,
            },
            signature: PhantomData,
        }
    }
}

/// Internal factory contract for the service DSL's typed provider operations.
#[doc(hidden)]
pub trait ServiceOperationFactory<S, A: Send + 'static, P: Send + 'static, R: Send + Sync + 'static>:
    Send + Sync + 'static
{
    /// Build the selected operation in its application's error channel.
    fn select<E, M>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        cleanup: Option<&crate::PreparedCleanupConfig<E>>,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<A, E, R>
    where
        E: Send + 'static,
        M: Fn(P) -> E + Send + Sync + 'static;
}

impl<S, A, P, R, O> ServiceOperationFactory<S, A, P, R> for O
where
    A: Send + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
    O: FnOnce(&S) -> Effect<A, P, R> + Send + Sync + 'static,
{
    fn select<E, M>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        cleanup: Option<&crate::PreparedCleanupConfig<E>>,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<A, E, R>
    where
        E: Send + 'static,
        M: Fn(P) -> E + Send + Sync + 'static,
    {
        map_provider_error(self(service), mapper, storage, cleanup)
    }
}

struct NativeSync<O, N> {
    operation: O,
    on_error: N,
}

impl<S, A, P, R, O, N, X> ServiceOperationFactory<S, A, P, R> for NativeSync<O, N>
where
    A: Send + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
    O: Fn(&S) -> Result<A, X> + Send + Sync + 'static,
    N: Fn(X) -> P + Send + Sync + 'static,
{
    fn select<E, M>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        _: Option<&crate::PreparedCleanupConfig<E>>,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<A, E, R>
    where
        E: Send + 'static,
        M: Fn(P) -> E + Send + Sync + 'static,
    {
        Effect::try_sync_once_build_with_storage(storage, || {
            let result = (self.operation)(service).map_err(self.on_error);
            (move || result, move |error| (mapper.value())(error))
        })
    }
}

struct NativeFuture<O, N> {
    operation: O,
    on_error: N,
}

impl<S, A, P, R, O, N, F, X> ServiceOperationFactory<S, A, P, R> for NativeFuture<O, N>
where
    A: Send + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
    X: Send + 'static,
    F: Future<Output = Result<A, X>> + Send + 'static,
    O: Fn(&S) -> F + Send + Sync + 'static,
    N: Fn(X) -> P + Send + Sync + 'static,
{
    fn select<E, M>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        _: Option<&crate::PreparedCleanupConfig<E>>,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<A, E, R>
    where
        E: Send + 'static,
        M: Fn(P) -> E + Send + Sync + 'static,
    {
        Effect::try_future_once_build_with_storage(storage, || {
            let future = (self.operation)(service);
            let on_error = self.on_error;
            (
                move |_| future,
                move |error| (mapper.value())(on_error(error)),
            )
        })
    }
}
/// Selected resource with provider-typed acquisition and disposal. Disposal consumes its payload;
/// scope ownership registers one finalizer and preserves the enclosing application's primary outcome.
pub struct ServiceResource<
    S,
    T: Send + Sync + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
    O = Operation<S, T, P, R>,
    D = Release<T, P, R>,
> {
    acquire: O,
    release: D,
    signature: PhantomData<Operation<S, T, P, R>>,
}
impl<S, T, P, R> ServiceResource<S, T, P, R>
where
    T: Send + Sync + 'static,
    P: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Describe acquisition and release without running either callback.
    pub fn new<O, D>(acquire: O, release: D) -> ServiceResource<S, T, P, R, O, D>
    where
        O: Fn(&S) -> Effect<T, P, R> + Send + Sync + 'static,
        D: Fn(T) -> Effect<(), P, R> + Send + Sync + 'static,
    {
        ServiceResource {
            acquire,
            release,
            signature: PhantomData,
        }
    }
}
/// Admission is limited to the existing typed operation and resource boundaries.
mod sealed {
    /// Prevents consumers from adding an alternate interpreter to selected-service binding.
    pub trait Sealed {}
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::Effect<A, E, R>
    {
    }
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::ResourceBinding<T, E, R>
    {
    }
    impl<S, A: Send + 'static, P: Send + 'static, R: Send + Sync + 'static, O> Sealed
        for super::ServiceOperation<S, A, P, R, O>
    {
    }
    impl<S, T: Send + Sync + 'static, P: Send + 'static, R: Send + Sync + 'static, O, D> Sealed
        for super::ServiceResource<S, T, P, R, O, D>
    {
    }
}
/// Typed selected-service bind contract. The mapper is applied only to provider operations.
#[doc(hidden)]
pub trait ServiceBindable<S, P: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>:
    sealed::Sealed
{
    /// Owned successful value or checked resource handle.
    type Value: Send + 'static;
    /// Prepare execution against the same selected service and owner scope.
    fn selected<M: Fn(P) -> E + Send + Sync + 'static>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        scope: Scope<E>,
        storage: &EffectConstruction<R, E>,
        frames: Option<&FramePool<'static>>,
    ) -> Effect<Self::Value, E, R>;
}
impl<S, P: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, A: Send + 'static>
    ServiceBindable<S, P, E, R> for Effect<A, E, R>
{
    /// Application success value.
    type Value = A;
    /// Application errors are already typed and must not be provider-mapped again.
    fn selected<M: Fn(P) -> E + Send + Sync + 'static>(
        self,
        _: &S,
        _: SharedFrameValue<M>,
        _: Scope<E>,
        _: &EffectConstruction<R, E>,
        _: Option<&FramePool<'static>>,
    ) -> Self {
        self
    }
}
impl<S, P: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, T: Send + Sync + 'static>
    ServiceBindable<S, P, E, R> for ResourceBinding<T, E, R>
{
    /// Checked application-resource handle.
    type Value = ResourceValue<T>;
    /// Register the existing binding once, retaining its original application-error channel.
    fn selected<M: Fn(P) -> E + Send + Sync + 'static>(
        self,
        _: &S,
        _: SharedFrameValue<M>,
        scope: Scope<E>,
        storage: &EffectConstruction<R, E>,
        _: Option<&FramePool<'static>>,
    ) -> Effect<Self::Value, E, R> {
        if let Some(cleanup) = scope
            .prepared_handle()
            .and_then(|scope| scope.cleanup_config().ok())
        {
            let cleanup = match cleanup.try_clone() {
                Ok(cleanup) => cleanup,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            return self.acquire_scoped_with_storage(storage, &cleanup, scope);
        }
        self.acquire_scoped(scope)
    }
}
impl<S, A, P, E, R, O> ServiceBindable<S, P, E, R> for ServiceOperation<S, A, P, R, O>
where
    A: Send + 'static,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    O: ServiceOperationFactory<S, A, P, R>,
{
    /// Provider operation success value.
    type Value = A;
    /// Map the provider operation's declared failure once while retaining all other channels.
    fn selected<M: Fn(P) -> E + Send + Sync + 'static>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        scope: Scope<E>,
        storage: &EffectConstruction<R, E>,
        _: Option<&FramePool<'static>>,
    ) -> Effect<A, E, R> {
        let cleanup = scope
            .prepared_handle()
            .and_then(|scope| scope.cleanup_config().ok());
        self.operation.select(service, mapper, cleanup, storage)
    }
}
impl<S, T, P, E, R, O, D> ServiceBindable<S, P, E, R> for ServiceResource<S, T, P, R, O, D>
where
    T: Send + Sync + 'static,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    O: Fn(&S) -> Effect<T, P, R> + Send + Sync + 'static,
    D: Fn(T) -> Effect<(), P, R> + Send + Sync + 'static,
{
    /// Checked provider-resource handle.
    type Value = ResourceValue<T>;
    /// Map acquisition and release consistently and register exactly one owned finalizer.
    fn selected<M: Fn(P) -> E + Send + Sync + 'static>(
        self,
        service: &S,
        mapper: SharedFrameValue<M>,
        scope: Scope<E>,
        storage: &EffectConstruction<R, E>,
        frames: Option<&FramePool<'static>>,
    ) -> Effect<Self::Value, E, R> {
        let acquire_mapper = match mapper.try_clone() {
            Ok(mapper) => mapper,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let cleanup = scope
            .prepared_handle()
            .and_then(|scope| scope.cleanup_config().ok());
        let release = self.release;
        if let Some(cleanup) = cleanup {
            let admission = (|| {
                let frames = frames.ok_or(MemoryError::MissingRuntimeStorage)?;
                let terminal =
                    crate::internal::runtime::PreparedNestedReservation::<(), P>::reserve(frames)?;
                let target = crate::effect_future! { exit_mapper_admit; cleanup: cleanup, }?;
                // One additional shared control frame holds the existing release
                // bundle plus its two execution-time context aliases. Its actual
                // inferred layout is admitted from the caller's selected pool.
                let admission = frames.reserve()?.initialize_shared(MetadataLock::new((
                    Some((terminal, target, mapper)),
                    None::<(
                        crate::internal::runtime::Context,
                        crate::internal::runtime::Context,
                    )>,
                )));
                let acquiring = admission.try_clone()?;
                Ok((admission, acquiring))
            })();
            let (admission, acquiring) = match admission {
                Ok(admission) => admission,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            let retained = cleanup.retained_entries();
            let acquire = map_provider_error(
                (self.acquire)(service),
                acquire_mapper,
                storage,
                Some(cleanup),
            );
            let on_capacity = storage.on_capacity;
            // This caller-funded recipe runs before provider acquisition. Release
            // consumes both admitted contexts without any late retain of T.
            let acquire = Effect::new_in(storage, move |env, context, finish| {
                let prepared = (|| {
                    let program = acquire.try_clone_preserving_refusal()?;
                    let cleanup = context.try_protected_context()?;
                    let execution = cleanup.try_capture()?;
                    Ok::<_, MemoryError>((program, cleanup, execution))
                })();
                let (program, cleanup, execution) = match prepared {
                    Ok(prepared) => prepared,
                    Err(error) => {
                        return crate::internal::runtime::finish(
                            finish,
                            crate::internal::runtime::capacity_failure(on_capacity, error),
                        );
                    }
                };
                let installed = install_resource_context(acquiring.value(), cleanup, execution);
                if !installed {
                    return crate::internal::runtime::finish(
                        finish,
                        Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into()),
                    );
                }
                program.execute(env, context, finish)
            });
            let binding = crate::effect_resource! { binding_future;
                storage: storage, acquire: acquire,
                release: move |value, _, env, _| {
                    let selected = admission.value().with(|state| state.0.take().zip(state.1.take()))
                        .map(|((terminal, target, mapper), (context, execution))| (release(value), terminal, target, mapper, context, execution));
                    async move {
                        let Some((program, terminal, target, mapper, context, execution)) = selected else {
                            return Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into());
                        };
                        let outcome = crate::internal::runtime::evaluate_composed_reserved(&context, terminal, |finish| {
                            program.execute(env, execution, finish)
                        }).await;
                        let transform = |error| (mapper.value())(error);
                        if let Exit::FinalizationFailed(details) = &outcome
                            && details.rest.mapping_bound().is_none_or(|bound| bound > retained)
                        {
                            return outcome.map_error(transform);
                        }
                        crate::effect_future! { exit_mapper_map; mapper: target, outcome: outcome, on_error: |error| (mapper.value())(error), }
                    }
                },
            };
            let cleanup = match cleanup.try_clone() {
                Ok(cleanup) => cleanup,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            return binding.acquire_scoped_with_storage(storage, &cleanup, scope);
        }
        let acquire = self.acquire;
        let scope = scope;
        select_ordinary_resource(
            &acquire,
            release,
            service,
            (mapper, acquire_mapper),
            &scope,
            storage,
        )
    }
}

/// Install the preadmitted release contexts before provider acquisition runs.
fn install_resource_context<T, C>(
    admission: &MetadataLock<ResourceAdmission<T, C>>,
    cleanup: C,
    execution: C,
) -> bool {
    admission.with(|state| {
        if state.0.is_some() && state.1.is_none() {
            state.1 = Some((cleanup, execution));
            true
        } else {
            false
        }
    })
}

/// Bind an ordinary resource after selecting the provider error mappers.
fn select_ordinary_resource<S, T, P, E, R, O, D, M>(
    acquire: &O,
    release: D,
    service: &S,
    mappers: (SharedFrameValue<M>, SharedFrameValue<M>),
    scope: &Scope<E>,
    storage: &EffectConstruction<R, E>,
) -> Effect<ResourceValue<T>, E, R>
where
    T: Send + Sync + 'static,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    O: Fn(&S) -> Effect<T, P, R> + Send + Sync + 'static,
    D: Fn(T) -> Effect<(), P, R> + Send + Sync + 'static,
    M: Fn(P) -> E + Send + Sync + 'static,
{
    let (mapper, acquire_mapper) = mappers;
    let release_storage = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_scope_acquire! {
        scope: scope,
        acquire: map_provider_error(acquire(service), acquire_mapper, storage, None),
        release: move |value| {
            let mapper = match mapper.try_clone() {
                Ok(mapper) => mapper,
                Err(error) => return Effect::construction_refused(&release_storage, error),
            };
            map_provider_error(release(value), mapper, &release_storage, None)
        },
    }
}

fn map_provider_error<A, P, E, R, M>(
    program: Effect<A, P, R>,
    mapper: SharedFrameValue<M>,
    storage: &EffectConstruction<R, E>,
    cleanup: Option<&crate::PreparedCleanupConfig<E>>,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(P) -> E + Send + Sync + 'static,
{
    let transform = move |error| (mapper.value())(error);
    if let Some(bound) = program.cleanup_bound()
        && let Some(cleanup) = cleanup
        && bound <= cleanup.retained_entries()
    {
        return crate::effect_map_error! {
            storage: storage, program: program, cleanup: cleanup, map: transform,
        };
    }
    program.fold_exit_with_storage(storage, move |outcome, _, _, finish| {
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            outcome.map_error(&transform)
        }))
        .unwrap_or_else(|panic| Exit::Die(crate::Defect::from_panic(panic)));
        finish
            .call(outcome)
            .unwrap_or(crate::internal::runtime::Step::Done)
    })
}
/// Generated service-body constructor; the returned Effect is one-shot for this selected handle.
#[doc(hidden)]
pub struct ServiceBody;
impl ServiceBody {
    /// Admit the retained mapper before selecting the receiver or entering the body.
    pub fn select<S, P, A, E, R, M>(
        storage: &crate::EffectConstruction<R, E>,
        scopes: &crate::PreparedScopePool<E>,
        selected: Effect<S, E, R>,
        mapper: M,
        body: impl Fn(
            S,
            SharedFrameValue<M>,
            crate::EffectConstruction<R, E>,
            crate::PreparedScopePool<E>,
        ) -> Effect<A, E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<A, E, R>
    where
        S: Send + Sync + 'static,
        P: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(P) -> E + Send + Sync + 'static,
    {
        let captured = (|| {
            Ok::<_, MemoryError>((
                storage.capture(mapper)?,
                storage.try_clone()?,
                scopes.try_clone()?,
            ))
        })();
        let (mapper, retained, scopes) = match captured {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::effect! { bind; storage: storage, program: selected,
            body: move |service| {
                let owners = (|| Ok::<_, MemoryError>((mapper.try_clone()?, retained.try_clone()?, scopes.try_clone()?)))();
                match owners {
                    Ok((mapper, construction, scopes)) => body(service, mapper, construction, scopes),
                    Err(error) => Effect::construction_refused(&retained, error),
                }
            },
        }
    }

    /// Execute an owned selection with a typed mapper and the application's original runtime context.
    /// Locals and native receiver operations are deferred until the Effect executes.
    pub fn from_body<S, P, A, E, R, M, F>(
        storage: &crate::EffectConstruction<R, E>,
        scopes: &crate::PreparedScopePool<E>,
        service: S,
        mapper: SharedFrameValue<M>,
        factory: impl FnOnce(ServiceContext<S, P, E, R, M>) -> F + Send + 'static,
    ) -> Effect<A, E, R>
    where
        S: Send + Sync + 'static,
        P: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(P) -> E + Send + Sync + 'static,
        F: Future<Output = Result<A, Exit<A, E>>> + Send + 'static,
    {
        let construction = match storage.try_clone() {
            Ok(construction) => construction,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        crate::internal::macro_future::async_workflow_with_storage(
            storage,
            scopes,
            move |context| async move {
                match factory(ServiceContext {
                    service,
                    mapper,
                    context,
                    construction,
                    provider_error: PhantomData,
                })
                .await
                {
                    Ok(value) => Exit::Success(value),
                    Err(failure) => failure,
                }
            },
        )
    }
}
/// Typed context of one selection; it borrows its owned receiver only inside the evaluation future.
#[doc(hidden)]
pub struct ServiceContext<
    S,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(P) -> E + Send + Sync + 'static,
> {
    /// Selected receiver; never a second environment/runtime selector.
    service: S,
    /// Explicit provider-to-application failure conversion.
    mapper: SharedFrameValue<M>,
    construction: EffectConstruction<R, E>,
    provider_error: PhantomData<fn(P)>,
    /// Existing Effect execution and lexical resource owner.
    context: MacroContext<E, R>,
}
impl<
    S,
    P: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(P) -> E + Send + Sync + 'static,
> ServiceContext<S, P, E, R, M>
{
    /// Borrow the owned service inside this evaluation, avoiding hidden receiver copies.
    pub const fn service(&self) -> &S {
        &self.service
    }
    /// Bind provider operations or ordinary application Effects through their distinct typed adapters.
    ///
    /// # Errors
    /// Returns the selected operation's nonsuccess `Exit`, or the caller's mapped capacity failure if mapper, scope or execution-context retention is refused.
    pub fn bind<B: ServiceBindable<S, P, E, R>, A: Send + 'static>(
        &self,
        program: B,
    ) -> impl Future<Output = Result<B::Value, Exit<A, E>>> + Send + 'static {
        // Selection prepares one owned Effect inside the executing callback.
        // The typed future shares the same execution and lexical scope handles.
        let admitted = (|| {
            Ok::<_, MemoryError>((
                self.mapper.try_clone()?,
                self.context.scope()?,
                self.context.try_share()?,
            ))
        })();
        let selected = admitted.map(|(mapper, scope, context)| {
            let program = program.selected(
                &self.service,
                mapper,
                scope,
                &self.construction,
                self.context.frames(),
            );
            (context, program)
        });
        let on_capacity = self.construction.on_capacity;
        async move {
            match selected {
                Ok((context, program)) => context.bind(program).await,
                Err(error) => Err(crate::internal::runtime::capacity_failure(
                    on_capacity,
                    error,
                )),
            }
        }
    }
    /// Observe interruption between native loop iterations under the same runtime.
    ///
    /// # Errors
    /// Returns `Exit::Interrupted` if cooperative cancellation is requested at this execution boundary.
    pub fn cooperate<A: Send + 'static>(
        &self,
    ) -> impl Future<Output = Result<(), Exit<A, E>>> + Send + '_ {
        self.context.cooperate()
    }
}

#[cfg(test)]
mod storage_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
    use crate::{PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits};
    use std::alloc::Layout;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn generated_service_recipes_hold_captured_callbacks_inline() {
        let label = Arc::new(7_u8);
        let operation_label = Arc::clone(&label);
        let release_label = Arc::clone(&label);
        let mapper_label = Arc::clone(&label);

        let (operation, operation_allocations) = crate::telemetry::counted_test_allocations(|| {
            crate::service! {
                operation: move |receiver: &u8| {
                    let result = *receiver + *operation_label;
                    let program: Effect<u8, u8> = crate::effect_sync! { body: move || result, };
                    program
                },
            }
        });
        let (resource, resource_allocations) = crate::telemetry::counted_test_allocations(|| {
            crate::service! {
                acquire: |receiver: &u8| {
                    let result = *receiver;
                    let program: Effect<u8, u8> = crate::effect_sync! { body: move || result, };
                    program
                },
                release: move |value: u8| {
                    let result = value == *release_label;
                    let program: Effect<(), u8> = crate::effect_sync! {
                        body: move || assert!(result),
                    };
                    program
                },
            }
        });
        let (native, native_allocations) = crate::telemetry::counted_test_allocations(|| {
            let label = Arc::clone(&mapper_label);
            let recipe: ServiceOperation<u8, (), u8, (), _> = crate::service! {
                future: |receiver: &u8| {
                    let error = *receiver;
                    async move { Err::<(), _>(error) }
                },
                on_error: move |error| error + *label,
            };
            recipe
        });
        assert_eq!(
            (
                operation_allocations,
                resource_allocations,
                native_allocations
            ),
            (0, 0, 0)
        );
        assert_eq!(Arc::strong_count(&label), 5);
        drop((operation, resource, native));
        assert_eq!(Arc::strong_count(&label), 2);
    }

    fn build_service_body_case(
        storage: &crate::EffectConstruction<(), MemoryError>,
        scopes: &crate::PreparedScopePool<MemoryError>,
        selections: &Arc<AtomicUsize>,
        mappings: &Arc<AtomicUsize>,
        provider_fails: bool,
        native_future: bool,
    ) -> Effect<(), MemoryError> {
        let selections = Arc::clone(selections);
        let mappings = Arc::clone(mappings);
        crate::service! {
            storage: storage, scopes: scopes,
            select: move |&(): &()| {
                selections.fetch_add(1, Ordering::SeqCst);
                7u8
            },
            on_error: move |error: u8| {
                assert_eq!(error, 7);
                mappings.fetch_add(1, Ordering::SeqCst);
                MemoryError::InvalidLayout
            },
            run |selected| {
                assert_eq!(*selected, 7);
                if provider_fails && native_future {
                    let operation = crate::service! {
                        future: |receiver: &u8| {
                            let error = *receiver - 1;
                            async move { Err::<(), _>(error) }
                        },
                        on_error: |error| error + 1,
                    };
                    operation?;
                } else if provider_fails {
                    let operation = crate::service! { sync: |receiver: &u8| Err::<(), _>(*receiver), };
                    operation?;
                }
                let application: Effect<(), MemoryError> = crate::effect_fail! { error: MemoryError::OwnerLimit, };
                application?
            },
        }
    }

    #[test]
    fn generated_service_body_admits_before_selection_and_maps_only_provider_errors()
    -> Result<(), MemoryError> {
        let region = RegionId::named("selected-service-body");
        let bytes = Bytes::new(2 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 24, layout)?;
        let limited = memory.frames(region, 1, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 96, layout)?,
            memory.frames(region, 24, layout)?,
        )?
        .with_cancellation(&memory, region, 8, 8)?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::prepare(&memory, region, 8, 0)?,
            memory.frames(
                region,
                8,
                PreparedCleanupPool::<MemoryError>::frame_layout(),
            )?,
        );
        let scopes = crate::effect_scope! { prepare_pool; memory: &memory, metadata: region, scopes: 1,
            limits: PreparedScopeLimits { finalizers: 0, segments: 0 }, callbacks: memory.frames(region, 8, layout)?, cleanup: cleanup,
        }?;
        let storage =
            crate::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
        let constrained =
            crate::effect! { construction; pool: &limited, on_capacity: std::convert::identity, }?;
        let selections = Arc::new(AtomicUsize::new(0));
        let mappings = Arc::new(AtomicUsize::new(0));
        let run = |program: Effect<(), MemoryError>| -> Result<_, MemoryError> {
            Ok(futures_executor::block_on(
                program.run_with_frames(Arc::new(()), frames.try_clone()?),
            ))
        };
        let (refused, allocations) = crate::telemetry::counted_test_allocations(|| {
            build_service_body_case(&constrained, &scopes, &selections, &mappings, true, false)
        });
        assert_eq!(allocations, 0);
        assert_eq!(run(refused)?, Exit::Fail(MemoryError::NoSlot));
        assert_eq!(selections.load(Ordering::SeqCst), 0);
        assert_eq!(mappings.load(Ordering::SeqCst), 0);
        assert_eq!(limited.active(), 0);
        for (provider_fails, native_future, expected) in [
            (true, false, MemoryError::InvalidLayout),
            (true, true, MemoryError::InvalidLayout),
            (false, false, MemoryError::OwnerLimit),
        ] {
            let (program, allocations) = crate::telemetry::counted_test_allocations(|| {
                build_service_body_case(
                    &storage,
                    &scopes,
                    &selections,
                    &mappings,
                    provider_fails,
                    native_future,
                )
            });
            assert_eq!(allocations, 0);
            assert_eq!(run(program)?, Exit::Fail(expected));
            assert_eq!(scopes.active(), 0);
            assert_eq!(recipes.active(), 0);
        }
        assert_eq!(selections.load(Ordering::SeqCst), 3);
        assert_eq!(mappings.load(Ordering::SeqCst), 2);
        Ok(())
    }
}
