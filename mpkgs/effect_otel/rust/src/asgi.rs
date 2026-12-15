//! Optional ASGI `RequestHooks` integration (`#[cfg(feature = "server")]`).
//!
//! Installs prepared `effect_otel::server::RequestHooks<AsgiBridgeError, AsgiBridgeEnv>` via
//! `RequestHooks::new_prepared` and `RequestHooks::install_prepared` onto `AsgiExtensionList`,
//! wires `set_otel_backend(backend, tracer)` on `AsgiExtensionList`, and projects W3C
//! `trace_id`/`span_id`/`trace_flags`/`parent_span_id` + regional `OtelContext` handle into
//! `AsgiScope.find_extension(EXT_OTEL_CONTEXT)` across all 3 dispatch tiers with zero
//! `Box<OtelAsgiHookStatsHandle>` and zero `Arc<OtelContext>`.

use crate::abi::{
    COtelAsgiStats, EXT_OTEL_CONTEXT_ID, OTEL_SPAN_ID_BYTES, OTEL_TRACE_ID_BYTES, saturating_u32,
};
use crate::ffi_guard;
use crate::spans::SharedContextGuard;
use crate::{OtelBridgeHandle, OtelBridgeState};
use asgi_server::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionHook, AsgiExtensionList, OwnedExtensionEntry,
};
use core::alloc::Layout;
use core::ffi::c_void;
use effect::memory::{RegionAllocator, RegionalOwner, SharedFrameValue};
use effect::{Defect, Effect, EffectConstruction, LogLevel, SpanOutcome};
use effect_otel::server::{
    PreparedRequestSpan, RequestHooks, RequestObservation, incoming_context,
};
use effect_otel::{KeyValue, NativeError, OtelContext, otel};
use effect_server::native::bytes::Bytes;
use effect_server::{Request, Server, ServerError};
use mojo_effect_bridge::abi::{BridgeStatus, MojoSlice};
use mojo_effect_bridge::allocator::regional_as_ref;
use opentelemetry::baggage::BaggageExt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// Lock a mutex while recovering cleanly if a prior holder panicked.
fn lock_mutex<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Wire format version byte at offset `0` of `EXT_OTEL_CONTEXT` projected headers.
pub const PROJECTED_OTEL_HEADER_VERSION: u8 = 1;
/// Fixed 48-byte header projected in `EXT_OTEL_CONTEXT` `OwnedExtensionEntry::data`.
///
/// Layout (little-endian):
/// - `[0]`: version (`PROJECTED_OTEL_HEADER_VERSION = 1`)
/// - `[1]`: `is_valid` (`0/1`)
/// - `[2]`: `trace_flags`
/// - `[3]`: `is_remote` (`0/1`)
/// - `[4..8]`: `baggage_count` (`u32 LE`)
/// - `[8..24]`: active server `trace_id` (`OTEL_TRACE_ID_BYTES = 16` bytes)
/// - `[24..32]`: active server `span_id` (`OTEL_SPAN_ID_BYTES = 8` bytes)
/// - `[32]`: `parent_valid` (`0/1`)
/// - `[33..40]`: reserved zero padding
/// - `[40..48]`: extracted incoming `parent_span_id` (`OTEL_SPAN_ID_BYTES = 8` bytes)
pub const PROJECTED_OTEL_HEADER_BYTES: usize = 48;

/// Zero-copy `Bytes::from_owner` payload keeping a regional `SharedContextGuard` alive for the
/// exact lifetime of `OwnedExtensionEntry` across all 3 ASGI dispatch tiers.
struct ProjectedOtelBytes {
    header: [u8; PROJECTED_OTEL_HEADER_BYTES],
    _keep_alive: Option<SharedContextGuard>,
}

impl AsRef<[u8]> for ProjectedOtelBytes {
    fn as_ref(&self) -> &[u8] {
        &self.header
    }
}

/// Shared runtime counters observed by `OtelAsgiHook` (`around_selection` + `on_exit`),
/// hosted inside a regional `SharedFrameValue` in `REGION_LIFECYCLE`.
#[derive(Default)]
pub struct OtelAsgiObserverState {
    /// Total requests traced by `around_selection`.
    pub requests_traced: AtomicU64,
    /// Total request completions observed by `on_exit`.
    pub completions_observed: AtomicU64,
    /// Total completions whose response committed.
    pub committed_completions: AtomicU64,
    /// Total completions whose primary outcome did not succeed.
    pub failed_completions: AtomicU64,
    /// Total completions where cleanup failed.
    pub cleanup_failed_completions: AtomicU64,
    /// Total completions with an observed elapsed duration.
    pub elapsed_observed: AtomicU64,
    last_ids: Mutex<([u8; OTEL_TRACE_ID_BYTES], [u8; OTEL_SPAN_ID_BYTES])>,
}

impl OtelAsgiObserverState {
    /// Snapshot atomic counters and last active span identity into C-ABI `COtelAsgiStats`.
    #[must_use]
    pub fn snapshot(&self) -> COtelAsgiStats {
        let (last_trace_id, last_span_id) = *lock_mutex(&self.last_ids);
        COtelAsgiStats {
            requests_traced: self.requests_traced.load(Ordering::Acquire),
            completions_observed: self.completions_observed.load(Ordering::Acquire),
            committed_completions: self.committed_completions.load(Ordering::Acquire),
            failed_completions: self.failed_completions.load(Ordering::Acquire),
            cleanup_failed_completions: self.cleanup_failed_completions.load(Ordering::Acquire),
            elapsed_observed: self.elapsed_observed.load(Ordering::Acquire),
            last_trace_id,
            last_span_id,
        }
    }

    /// Record the latest valid `(trace_id, span_id)` observed on request completion.
    fn record_last_ids(&self, ctx: &OtelContext) {
        let sc = ctx.span_context();
        if sc.is_valid() {
            let mut guard = lock_mutex(&self.last_ids);
            *guard = (sc.trace_id().to_bytes(), sc.span_id().to_bytes());
        }
    }
}

/// Opaque C-ABI handle pointing directly into a regional `SharedFrameValue<OtelAsgiObserverState>`
/// stored inside `REGION_LIFECYCLE` (ZERO `Box::new`).
#[repr(transparent)]
pub struct OtelAsgiHookStatsHandle(OtelAsgiObserverState);

/// ASGI extension hook installing prepared `effect_otel::server::RequestHooks`
/// and projecting `EXT_OTEL_CONTEXT` into `AsgiScope`.
pub struct OtelAsgiHook {
    bridge_state: RegionalOwner<OtelBridgeState, RegionAllocator<'static>>,
    span_prefix: Arc<str>,
    emit_completion_logs: bool,
    observer: SharedFrameValue<OtelAsgiObserverState>,
}

impl OtelAsgiHook {
    /// Construct a new `OtelAsgiHook` sharing the consumer's prepared `OtelBridgeHandle`
    /// and reserving its regional observer frame from `REGION_LIFECYCLE`'s `controls` pool.
    ///
    /// # Errors
    /// Returns `BridgeStatus` if regional state ownership or observer frame reservation fails.
    pub fn new(
        handle: &OtelBridgeHandle,
        span_prefix: impl Into<Arc<str>>,
        emit_completion_logs: bool,
    ) -> Result<(Self, SharedFrameValue<OtelAsgiObserverState>), BridgeStatus> {
        let bridge_state = handle.shared_state().map_err(BridgeStatus::from_memory)?;
        let controls = bridge_state
            .controls_pool()
            .map_err(BridgeStatus::from_memory)?;
        let observer = controls
            .reserve::<OtelAsgiObserverState>()
            .map_err(BridgeStatus::from_memory)?
            .initialize_shared(OtelAsgiObserverState::default());
        let observer_for_hook = observer.try_clone().map_err(BridgeStatus::from_memory)?;
        Ok((
            Self {
                bridge_state,
                span_prefix: span_prefix.into(),
                emit_completion_logs,
                observer: observer_for_hook,
            },
            observer,
        ))
    }

    /// Install both `AsgiExtensionList::set_otel_backend(...)` and this `AsgiExtensionHook`
    /// onto `extensions`.
    ///
    /// # Errors
    /// Returns `BridgeStatus::MemoryClosed` if the `OTel` bridge resources were already torn down.
    pub fn install_onto(self, extensions: &mut AsgiExtensionList) -> Result<(), BridgeStatus> {
        let (backend, tracer) = self.bridge_state.try_backend_and_tracer()?;
        extensions.set_otel_backend(backend, tracer);
        extensions.push(Arc::new(self));
        Ok(())
    }
}

/// Record completion counters and construct a framed log or no-op completion Effect in `storage`.
fn observe_request_completion(
    stats: &OtelAsgiObserverState,
    storage: &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    summary: &RequestObservation,
    emit_logs: bool,
) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
    stats.completions_observed.fetch_add(1, Ordering::AcqRel);
    if summary.committed {
        stats.committed_completions.fetch_add(1, Ordering::AcqRel);
    }
    let failed = !matches!(summary.primary, SpanOutcome::Succeeded);
    if failed {
        stats.failed_completions.fetch_add(1, Ordering::AcqRel);
    }
    if summary.cleanup_failed {
        stats
            .cleanup_failed_completions
            .fetch_add(1, Ordering::AcqRel);
    }
    if summary.elapsed.is_some() {
        stats.elapsed_observed.fetch_add(1, Ordering::AcqRel);
    }
    stats.record_last_ids(&summary.context);
    if emit_logs {
        let (level, message) = if summary.cleanup_failed {
            (LogLevel::Error, "asgi.request.cleanup_failed")
        } else if failed {
            (LogLevel::Error, "asgi.request.failed")
        } else {
            (LogLevel::Info, "asgi.request.completed")
        };
        otel! {
            log;
            storage: storage,
            level: level,
            message: message,
        }
    } else {
        effect::effect_sync! {
            storage: storage,
            body: || (),
        }
    }
}

/// Stateless native error projection passed to `RequestHooks::new_prepared`.
#[allow(clippy::needless_pass_by_value)]
fn map_request_hook_error(native_err: NativeError) -> AsgiBridgeError {
    match native_err {
        NativeError::Memory(mem) => AsgiBridgeError::Server(ServerError::Memory(mem)),
        NativeError::NoActiveSpan => AsgiBridgeError::Bridge("otel request hook: no active span"),
        NativeError::Parent(_) => {
            AsgiBridgeError::Bridge("otel request hook: invalid parent context")
        }
        NativeError::ProviderClosed => {
            AsgiBridgeError::Bridge("otel request hook: provider closed")
        }
        NativeError::Native(_) => {
            AsgiBridgeError::Bridge("otel request hook: native telemetry error")
        }
    }
}

/// Concrete prepared request-metadata callback shared between `OtelAsgiHook::apply_to_server`
/// and `request_hooks_control_frame_layout`.
fn make_metadata_callback(
    observer: Option<SharedFrameValue<OtelAsgiObserverState>>,
    prefix: Option<Arc<str>>,
) -> impl Fn(&Request, &mut dyn FnMut(PreparedRequestSpan<'_>)) + Send + Sync + 'static {
    move |request: &Request, emit: &mut dyn FnMut(PreparedRequestSpan<'_>)| {
        if let Some(obs) = observer.as_ref() {
            obs.value().requests_traced.fetch_add(1, Ordering::AcqRel);
        }
        let method = request.method().as_str();
        let path = request.uri().path();
        let span_name = match prefix.as_deref() {
            Some(text) if !text.is_empty() => text,
            Some(_) | None => method,
        };
        let attrs = [
            KeyValue::new("http.request.method", method.to_owned()),
            KeyValue::new("url.path", path.to_owned()),
        ];
        emit(PreparedRequestSpan {
            name: span_name,
            attributes: &attrs,
        });
    }
}

/// Concrete prepared completion-observer callback shared between `OtelAsgiHook::apply_to_server`
/// and `request_hooks_control_frame_layout`.
fn make_observe_callback(
    observer: Option<SharedFrameValue<OtelAsgiObserverState>>,
    storage: Option<EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>>,
    emit_logs: bool,
) -> impl Fn(RequestObservation) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> + Send + Sync + 'static
{
    move |summary: RequestObservation| {
        if let (Some(obs), Some(storage)) = (observer.as_ref(), storage.as_ref()) {
            observe_request_completion(obs.value(), storage, &summary, emit_logs)
        } else {
            effect::effect_sync! {
                body: || (),
            }
        }
    }
}

/// Exact control-frame layout reserved in `REGION_LIFECYCLE`'s `controls` pool by
/// `RequestHooks::new_prepared` for `OtelAsgiHook` (zero heap allocations).
#[must_use]
pub fn request_hooks_control_frame_layout() -> Layout {
    let metadata = make_metadata_callback(None, None);
    let observe = make_observe_callback(None, None, false);
    RequestHooks::<AsgiBridgeError, AsgiBridgeEnv>::control_frame_layout(&metadata, &observe)
}

impl AsgiExtensionHook for OtelAsgiHook {
    fn apply_to_server(
        &self,
        server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        let controls = self
            .bridge_state
            .controls_pool()
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
        let propagation = self
            .bridge_state
            .propagation()
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
        let storage: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError> = effect::effect! {
            construction;
            pool: &controls,
            on_capacity: |err| AsgiBridgeError::Server(ServerError::Memory(err)),
        }
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
        let observe_storage = storage
            .try_clone()
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;

        let prefix = Arc::clone(&self.span_prefix);
        let core_span_name = if prefix.is_empty() {
            Arc::from("asgi.request")
        } else {
            Arc::clone(&prefix)
        };
        let obs_meta = self
            .observer
            .try_clone()
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
        let obs_done = self
            .observer
            .try_clone()
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;

        let hooks = RequestHooks::<AsgiBridgeError, AsgiBridgeEnv>::new_prepared(
            &controls,
            &storage,
            core_span_name,
            make_metadata_callback(Some(obs_meta), Some(prefix)),
            make_observe_callback(
                Some(obs_done),
                Some(observe_storage),
                self.emit_completion_logs,
            ),
            map_request_hook_error,
        )
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;

        hooks
            .install_prepared(server, propagation)
            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))
    }

    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
        let current = opentelemetry::Context::current();
        let active_ctx = OtelContext::from_native(&current);
        let incoming = incoming_context(request);

        let effective = if active_ctx.span_context().is_valid() {
            active_ctx
        } else if let Some(inc) = incoming.clone() {
            inc
        } else {
            active_ctx
        };

        let sc = effective.span_context();
        let baggage_count = saturating_u32(effective.native().baggage().len());
        let baggage_le = baggage_count.to_le_bytes();
        let trace_bytes = sc.trace_id().to_bytes();
        let span_bytes = sc.span_id().to_bytes();
        let (parent_valid, parent_span_bytes) =
            incoming.map_or((0_u8, [0_u8; OTEL_SPAN_ID_BYTES]), |parent_ctx| {
                let psc = parent_ctx.span_context();
                (u8::from(psc.is_valid()), psc.span_id().to_bytes())
            });

        let mut header = [0_u8; PROJECTED_OTEL_HEADER_BYTES];
        if let Some(prefix) = header.get_mut(0..4) {
            prefix.copy_from_slice(&[
                PROJECTED_OTEL_HEADER_VERSION,
                u8::from(sc.is_valid()),
                sc.trace_flags().to_u8(),
                u8::from(sc.is_remote()),
            ]);
        }
        if let Some(dst) = header.get_mut(4..8) {
            dst.copy_from_slice(&baggage_le);
        }
        if let Some(dst) = header.get_mut(8..24) {
            dst.copy_from_slice(&trace_bytes);
        }
        if let Some(dst) = header.get_mut(24..32) {
            dst.copy_from_slice(&span_bytes);
        }
        if let Some(flag) = header.get_mut(32) {
            *flag = parent_valid;
        }
        if let Some(dst) = header.get_mut(40..48) {
            dst.copy_from_slice(&parent_span_bytes);
        }

        let (opaque_handle, keep_alive) = match self.bridge_state.checkout_shared_context(effective)
        {
            Ok(guard) => (guard.as_ptr().cast_mut().cast::<c_void>(), Some(guard)),
            Err(err) => {
                self.bridge_state.record_diagnostic(&Defect::from(err));
                (core::ptr::null_mut(), None)
            }
        };
        let data = Bytes::from_owner(ProjectedOtelBytes {
            header,
            _keep_alive: keep_alive,
        });

        out.push(OwnedExtensionEntry {
            extension_id: EXT_OTEL_CONTEXT_ID,
            data,
            opaque_handle,
        });
    }
}

/// Install `OtelAsgiHook` + `set_otel_backend` onto an `AsgiExtensionList` across C-ABI.
///
/// # Safety
/// - `extensions_ptr` must be a valid `*mut AsgiExtensionList` from `AsgiExtensions.raw_handle()`.
/// - `otel_handle_ptr` must be a valid `*const OtelBridgeHandle` from `effect_otel_create`.
/// - `span_prefix` may be null or a valid `MojoSlice` pointing to UTF-8 bytes.
/// - `out_stats_handle` may be null or a valid writable pointer receiving a regional
///   `*mut OtelAsgiHookStatsHandle` (released via `effect_otel_asgi_stats_destroy`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_install_asgi_hook(
    extensions_ptr: *mut c_void,
    otel_handle_ptr: *const OtelBridgeHandle,
    span_prefix: *const MojoSlice,
    emit_completion_logs: u8,
    out_stats_handle: *mut *mut OtelAsgiHookStatsHandle,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if extensions_ptr.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller passed a live `OtelBridgeHandle` created by `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(otel_handle_ptr.cast()) })
        else {
            return BridgeStatus::Invalid.as_i32();
        };
        // SAFETY: caller passed a live `AsgiExtensionList` pointer from `AsgiExtensions.raw_handle()`.
        let extensions = unsafe { &mut *extensions_ptr.cast::<AsgiExtensionList>() };
        let prefix = if span_prefix.is_null() {
            ""
        } else {
            // SAFETY: caller guarantees `span_prefix` points to valid UTF-8 bytes.
            let Some(bytes) = (unsafe { (*span_prefix).as_bytes() }) else {
                return BridgeStatus::Invalid.as_i32();
            };
            let Ok(text) = core::str::from_utf8(bytes) else {
                return BridgeStatus::Invalid.as_i32();
            };
            text
        };

        let (hook, observer) = match OtelAsgiHook::new(handle, prefix, emit_completion_logs != 0) {
            Ok(pair) => pair,
            Err(err) => return err.as_i32(),
        };
        if let Err(err) = hook.install_onto(extensions) {
            return err.as_i32();
        }
        if !out_stats_handle.is_null() {
            let raw_stats = match handle.register_asgi_stats(observer) {
                Ok(ptr) => ptr,
                Err(err) => return BridgeStatus::from_memory(err).as_i32(),
            };
            // SAFETY: caller supplied a valid writable out-pointer.
            unsafe { *out_stats_handle = raw_stats };
        }
        BridgeStatus::Ok.as_i32()
    })
}

/// Snapshot `COtelAsgiStats` from a regional `OtelAsgiHookStatsHandle`.
///
/// # Safety
/// `stats_handle` and `out_stats` must be non-null valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_asgi_stats(
    stats_handle: *const OtelAsgiHookStatsHandle,
    out_stats: *mut COtelAsgiStats,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if stats_handle.is_null() || out_stats.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: validated non-null pointers into live regional `SharedFrameValue<OtelAsgiObserverState>`.
        let handle = unsafe { &*stats_handle };
        unsafe { *out_stats = handle.0.snapshot() };
        BridgeStatus::Ok.as_i32()
    })
}

/// Release a regional `OtelAsgiHookStatsHandle` allocated by `effect_otel_install_asgi_hook`.
///
/// # Safety
/// `otel_handle_ptr` must be null or the live `*const OtelBridgeHandle` that owns `stats_handle`;
/// `stats_handle` must be null or previously returned by `effect_otel_install_asgi_hook`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_asgi_stats_destroy(
    otel_handle_ptr: *const OtelBridgeHandle,
    stats_handle: *mut OtelAsgiHookStatsHandle,
) {
    ffi_guard((), || {
        if stats_handle.is_null() {
            return;
        }
        // SAFETY: caller passes live `OtelBridgeHandle` or null.
        if let Some(handle) =
            unsafe { regional_as_ref::<OtelBridgeHandle>(otel_handle_ptr.cast()) }
        {
            handle.unregister_asgi_stats(stats_handle);
        }
    });
}
