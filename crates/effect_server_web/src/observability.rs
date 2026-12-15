//! Optional OTel composition over the delivered Server request/context bridge.
//!
//! This module owns no exporter, span engine or provider runtime. Context extraction
//! is installed by Server's outer selection envelope before authentication and
//! request projection; its single span wraps body delivery, scope finalization and
//! terminal observation using the existing one-way OTel-to-Server integration.

use effect::memory::{FramePool, MemoryError};
use effect::{Effect, EffectConstruction, PreparedAdmissionError, PreparedProviderAdmission};
use effect_otel::server::{PreparedRequestSpan, RequestHooks, RequestObservation, RequestSpan};
use effect_otel::{HasOtel, NativeError, Propagation};
use effect_server::{Request, Server};
use std::alloc::Layout;
use std::sync::Arc;

/// Prepared observation gate paired with the application's typed capacity mapper.
struct ObservationAdmission<E> {
    /// Regional prepared concurrency control guarding request span admission.
    control: PreparedProviderAdmission,
    /// Zero-allocation capacity-refusal mapper.
    on_capacity: fn(PreparedAdmissionError) -> E,
}

impl<E> ObservationAdmission<E> {
    /// Retain the prepared admission handle without allocating.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            control: self.control.try_clone()?,
            on_capacity: self.on_capacity,
        })
    }
}

/// Reusable selected `OTel` request composition, borrowing host-owned SDK services
/// through R. Provider acquisition/shutdown remains in `effect_otel`'s scoped owner.
#[must_use]
pub struct Observability<E: Send + 'static, R: HasOtel + Send + Sync + 'static> {
    /// Regional construction capability framing optional admission wrappers.
    storage: EffectConstruction<R, E>,
    /// Official selected propagator stack; no custom carrier parser exists in Web.
    propagation: Propagation,
    /// Selected safe span metadata, terminal observation and typed error mapping.
    hooks: RequestHooks<E, R>,
    /// Optional selected request-span admission gate and typed capacity mapper.
    admission: Option<ObservationAdmission<E>>,
}
impl<E: Send + 'static, R: HasOtel + Send + Sync + 'static> Observability<E, R> {
    /// Exact control-frame layout reserved from `frames` by [`Self::new_prepared`]
    /// for the supplied prepared metadata and completion observer closures.
    #[must_use]
    pub const fn control_frame_layout<M, O>(metadata: &M, observe: &O) -> Layout
    where
        M: Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync + 'static,
        O: Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        RequestHooks::<E, R>::control_frame_layout(metadata, observe)
    }

    /// Share immutable native selection/callbacks without creating another provider.
    ///
    /// # Errors
    /// Returns the actual memory refusal if construction, propagation, hooks, or admission handles cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: self.storage.try_clone()?,
            propagation: self.propagation.try_clone()?,
            hooks: self.hooks.try_clone()?,
            admission: self
                .admission
                .as_ref()
                .map(ObservationAdmission::try_clone)
                .transpose()?,
        })
    }

    /// Retain selected official propagation, safe metadata, signal routing and errors.
    ///
    /// # Errors
    /// Returns the actual memory refusal if `storage` cannot be retained.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        propagation: Propagation,
        metadata: impl Fn(&Request) -> RequestSpan + Send + Sync + 'static,
        observe: impl Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
        errors: impl Fn(NativeError) -> E + Send + Sync + 'static,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: storage.try_clone()?,
            propagation,
            hooks: RequestHooks::new(storage, metadata, observe, errors)?,
            admission: None,
        })
    }

    /// Store prepared request metadata and completion observer callbacks in one
    /// caller-provisioned regional frame from `frames` (zero global-heap `Arc`s
    /// for closures and zero per-request span-name/attribute heap allocations).
    ///
    /// # Errors
    /// Returns the actual memory refusal if `frames` or `storage` cannot admit the hook payload.
    pub fn new_prepared<M, O>(
        frames: &FramePool<'static>,
        storage: &EffectConstruction<R, E>,
        propagation: Propagation,
        core_span_name: Arc<str>,
        metadata: M,
        observe: O,
        errors: fn(NativeError) -> E,
    ) -> Result<Self, MemoryError>
    where
        M: Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync + 'static,
        O: Fn(RequestObservation) -> Effect<(), E, R> + Send + Sync + 'static,
    {
        Ok(Self {
            storage: storage.try_clone()?,
            propagation,
            hooks: RequestHooks::new_prepared(
                frames,
                storage,
                core_span_name,
                metadata,
                observe,
                errors,
            )?,
            admission: None,
        })
    }

    /// Select prepared request-span controls before native extraction.
    pub fn with_prepared_admission(
        mut self,
        control: PreparedProviderAdmission,
        on_capacity: fn(PreparedAdmissionError) -> E,
    ) -> Self {
        self.admission = Some(ObservationAdmission {
            control,
            on_capacity,
        });
        self
    }

    /// Wrap `server` with the optional prepared admission envelope framed in `self.storage`.
    fn wrap_admission(&self, server: Server<E, R>) -> Result<Server<E, R>, E> {
        let Some(admission) = &self.admission else {
            return Ok(server);
        };
        let admission = admission
            .try_clone()
            .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))?;
        let install_storage = self
            .storage
            .try_clone()
            .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))?;
        Ok(effect_server::server! {
            source: server,
            around_selection(move |_, complete| {
                let inner_storage = match install_storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => return Effect::construction_refused(&install_storage, error),
                };
                crate::admission::prepared_independent(
                    &install_storage,
                    &admission.control,
                    move || match complete.try_clone_recipe() {
                        Ok(effect) => effect,
                        Err(error) => Effect::construction_refused(&inner_storage, error),
                    },
                    admission.on_capacity,
                )
            }),
        })
    }

    /// Install the actual `effect_otel::server` `around_selection` bridge. It extracts
    /// the parent and opens the same span before authentication/RequestBinding;
    /// request ownership, selected environment and joined async cleanup remain
    /// entirely with Server/Effect through body delivery and final observation.
    ///
    /// # Errors
    /// Returns the configured telemetry error if propagation or request hooks cannot be retained.
    pub fn install(&self, server: Server<E, R>) -> Result<Server<E, R>, E> {
        let propagation = self
            .propagation
            .try_clone()
            .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))?;
        let server = self.wrap_admission(server)?;
        effect_otel::otel! {
            install_request_hooks;
            hooks: self.hooks,
            server: server,
            propagation: propagation,
        }
        .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))
    }

    /// Install prepared regional hooks onto `server`, rejecting ordinary heap-backed
    /// [`Self::new`] instances with [`MemoryError::UnsupportedRunContract`].
    ///
    /// # Errors
    /// Returns the configured telemetry error if these hooks were not built with
    /// [`Self::new_prepared`] or if regional ownership cannot be retained.
    pub fn install_prepared(&self, server: Server<E, R>) -> Result<Server<E, R>, E> {
        let propagation = self
            .propagation
            .try_clone()
            .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))?;
        let server = self.wrap_admission(server)?;
        self.hooks
            .install_prepared(server, propagation)
            .map_err(|error| self.hooks.map_error(NativeError::Memory(error)))
    }
}
