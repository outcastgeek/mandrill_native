//! Explicit distributed contexts and native propagation without global state.

/// Prepared native span records and checked metadata redaction backing.
mod prepared;

pub use prepared::{PreparedPropagationCapacity, PreparedPropagationCarriers};

use crate::NativeError;
use effect::http::{
    HttpRequest, HttpResponse, HttpResponseStorage, HttpTransport, TransportFuture,
};
use effect::{Cancellation, Defect};
use opentelemetry::baggage::BaggageExt;
use opentelemetry::propagation::{Extractor, Injector, TextMapPropagator};
use opentelemetry::trace::TraceContextExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

/// Private context carrier retaining the 64-bit parent span ID across native context handoffs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct AttachedParentSpanId(u64);

/// Read the attached 64-bit parent span ID carried in a native OpenTelemetry context, if present.
pub fn attached_parent_span_id(context: &opentelemetry::Context) -> Option<u64> {
    context.get::<AttachedParentSpanId>().map(|id| id.0)
}

/// Attach an explicit 64-bit parent span ID (`0` for root spans) onto a native OpenTelemetry context.
pub fn with_attached_parent_span_id(
    context: &opentelemetry::Context,
    parent_span_id: u64,
) -> opentelemetry::Context {
    context.with_value(AttachedParentSpanId(parent_span_id))
}

/// Detached distributed identity, flags, tracestate and baggage.
///
/// This retains no live local span owner. Re-entry is explicit and does not
/// authorize application services; those continue to be selected through `R`.
#[derive(Clone, Default)]
pub struct OtelContext {
    /// Native immutable context with its live span replaced by a nonrecording one.
    native: opentelemetry::Context,
    /// Optional 64-bit parent span identifier (`0` when root or absent).
    parent_span_id: u64,
}

impl OtelContext {
    /// Capture only propagation identity from a native context.
    /// Baggage, W3C `tracestate`, and attached `parent_span_id` remain immutable;
    /// no ambient context is changed.
    #[must_use]
    pub fn from_native(context: &opentelemetry::Context) -> Self {
        let parent_span_id = attached_parent_span_id(context).unwrap_or(0);
        let mut detached = if context.has_active_span() {
            opentelemetry::Context::new()
                .with_remote_span_context(context.span().span_context().clone())
        } else {
            opentelemetry::Context::new()
        };
        if parent_span_id != 0 {
            detached = detached.with_value(AttachedParentSpanId(parent_span_id));
        }
        let baggage = context.baggage();
        if baggage.is_empty() {
            return Self {
                native: detached,
                parent_span_id,
            };
        }
        let baggage = baggage.iter().map(|(key, (value, metadata))| {
            opentelemetry::baggage::KeyValueMetadata::new(
                key.clone(),
                value.clone(),
                metadata.clone(),
            )
        });
        Self {
            native: detached.with_baggage(baggage),
            parent_span_id,
        }
    }

    /// Borrow the exact native context for a custom carrier or host adapter.
    #[must_use]
    pub const fn native(&self) -> &opentelemetry::Context {
        &self.native
    }

    /// Consume this detached context and return its underlying native context without cloning.
    pub(crate) fn into_native(self) -> opentelemetry::Context {
        self.native
    }

    /// Borrow distributed IDs; these are independent of `effect::SpanId`.
    #[must_use]
    pub fn span_context(&self) -> opentelemetry::trace::SpanContext {
        self.native.span().span_context().clone()
    }

    /// Return the 64-bit parent span identifier (`0` when root or absent).
    #[must_use]
    pub const fn parent_span_id(&self) -> u64 {
        self.parent_span_id
    }

    /// Construct a detached remote [`OtelContext`] directly from W3C 128-bit trace ID halves,
    /// 64-bit span ID, and 8-bit trace flags.
    #[must_use]
    pub fn from_trace_ids(
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
        trace_flags: u8,
    ) -> Self {
        Self::from_trace_ids_with_parent(trace_id_hi, trace_id_lo, span_id, 0, trace_flags)
    }

    /// Construct a detached remote [`OtelContext`] directly from W3C 128-bit trace ID halves,
    /// 64-bit span ID, 64-bit parent span ID (`0` when root or absent), and 8-bit trace flags.
    #[must_use]
    pub fn from_trace_ids_with_parent(
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
        parent_span_id: u64,
        trace_flags: u8,
    ) -> Self {
        let trace_bytes = ((u128::from(trace_id_hi) << 64) | u128::from(trace_id_lo)).to_be_bytes();
        let sc = opentelemetry::trace::SpanContext::new(
            opentelemetry::trace::TraceId::from_bytes(trace_bytes),
            opentelemetry::trace::SpanId::from_bytes(span_id.to_be_bytes()),
            opentelemetry::trace::TraceFlags::new(trace_flags),
            true,
            opentelemetry::trace::TraceState::default(),
        );
        let mut native = opentelemetry::Context::new().with_remote_span_context(sc);
        if parent_span_id != 0 {
            native = native.with_value(AttachedParentSpanId(parent_span_id));
        }
        Self {
            native,
            parent_span_id,
        }
    }

    /// Extract `(trace_id_hi, trace_id_lo, span_id, trace_flags)` when this context holds a valid
    /// OpenTelemetry `SpanContext`.
    #[must_use]
    pub fn trace_ids(&self) -> Option<(u64, u64, u64, u8)> {
        let sc = self.span_context();
        sc.is_valid().then(|| split_span_context(&sc))
    }

    /// Extract `(trace_id_hi, trace_id_lo, span_id, parent_span_id, trace_flags)` when this
    /// context holds a valid OpenTelemetry `SpanContext`.
    #[must_use]
    pub fn trace_ids_with_parent(&self) -> Option<(u64, u64, u64, u64, u8)> {
        let sc = self.span_context();
        sc.is_valid().then(|| {
            let (hi, lo, sid, flags) = split_span_context(&sc);
            (hi, lo, sid, self.parent_span_id, flags)
        })
    }

    /// Scope an immutable baggage update, including optional native metadata, while preserving
    /// W3C `tracestate` and `parent_span_id`.
    /// The caller owns selection/redaction of entries before propagation.
    #[must_use]
    pub fn with_baggage(
        &self,
        entries: impl IntoIterator<Item = opentelemetry::baggage::KeyValueMetadata>,
    ) -> Self {
        let existing = self
            .native
            .baggage()
            .iter()
            .map(|(key, (value, metadata))| {
                opentelemetry::baggage::KeyValueMetadata::new(
                    key.clone(),
                    value.clone(),
                    metadata.clone(),
                )
            });
        Self {
            native: self.native.with_baggage(existing.chain(entries)),
            parent_span_id: self.parent_span_id,
        }
    }
}

impl std::fmt::Debug for OtelContext {
    /// Report identity availability and baggage count without exporting values.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OtelContext")
            .field("valid", &self.span_context().is_valid())
            .field("has_parent_span_id", &(self.parent_span_id != 0))
            .field("baggage_entries", &self.native.baggage().len())
            .finish()
    }
}

/// Caller-selected official propagator; no process-global propagator is read.
pub struct Propagation {
    /// SDK implementation supplies wire syntax and custom carrier semantics.
    native: effect::memory::ErasedSharedFrame,
    /// Selected tracing dispatch retained while native telemetry is emitted.
    dispatch: fn(&effect::memory::ErasedSharedFrame) -> Option<&dyn TextMapPropagator>,
    /// Reusable propagation-carrier storage provisioned before runtime use.
    carriers: Option<effect::memory::SharedFrameValue<PreparedPropagationCarriers>>,
}

impl Propagation {
    /// Exact control-frame layout reserved from `frames` by [`Self::new`] for propagator `P`.
    #[must_use]
    pub const fn control_frame_layout<P: TextMapPropagator + Send + Sync + 'static>()
    -> std::alloc::Layout {
        std::alloc::Layout::new::<P>()
    }

    /// Retain the selected native propagator in caller-provided construction storage.
    ///
    /// # Errors
    /// Returns the actual frame reservation refusal for the selected propagator.
    pub fn new<P: TextMapPropagator + Send + Sync + 'static>(
        frames: &effect::memory::FramePool<'static>,
        propagator: P,
    ) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            native: frames
                .reserve()?
                .initialize_shared(propagator)
                .into_erased(),
            dispatch: |owner| {
                owner
                    .downcast_ref::<P>()
                    .map(|value| value as &dyn TextMapPropagator)
            },
            carriers: None,
        })
    }

    /// Retain the same regional propagator through its last actual consumer.
    ///
    /// # Errors
    /// Returns the actual memory refusal if propagator or carrier ownership
    /// cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            native: self.native.try_clone()?,
            dispatch: self.dispatch,
            carriers: self
                .carriers
                .as_ref()
                .map(effect::memory::SharedFrameValue::try_clone)
                .transpose()?,
        })
    }

    /// Native runtime boundary exposed by the example application.
    fn native(&self) -> Result<&dyn TextMapPropagator, NativeError> {
        (self.dispatch)(&self.native).ok_or(NativeError::Memory(
            effect::memory::MemoryError::UnsupportedRunContract,
        ))
    }

    /// Select regional outbound staging and incoming Server HTTP carrier snapshots.
    #[must_use]
    pub fn with_prepared_carriers(
        mut self,
        carriers: effect::memory::SharedFrameValue<PreparedPropagationCarriers>,
    ) -> Self {
        self.carriers = Some(carriers);
        self
    }

    /// Inject the explicit snapshot into a borrowed custom carrier.
    /// A propagator panic is returned as a checked native error.
    ///
    /// # Errors
    /// Returns a memory error for refused carrier storage or unsupported
    /// propagator ownership, or a native error if the propagator panics.
    pub fn inject(
        &self,
        context: &OtelContext,
        carrier: &mut dyn Injector,
    ) -> Result<(), NativeError> {
        self.inject_with(carrier, |native, carrier| {
            native.inject_context(context.native(), carrier);
        })
    }

    /// Stage propagation fields before committing them to the destination injector.
    fn inject_with(
        &self,
        carrier: &mut dyn Injector,
        inject: impl FnOnce(&dyn TextMapPropagator, &mut dyn Injector),
    ) -> Result<(), NativeError> {
        catch_unwind(AssertUnwindSafe(|| {
            if let Some(carriers) = &self.carriers {
                let mut staging = carriers.value().reserve()?;
                inject(self.native()?, &mut staging);
                staging.emit(carrier)?;
            } else {
                inject(self.native()?, carrier);
            }
            Ok(())
        }))
        .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))?
    }

    /// Extract a carrier against an explicit base (including its baggage).
    /// Malformed/absent values follow the selected propagator's native behavior.
    /// Custom extractors own their carrier storage.
    ///
    /// # Errors
    /// Returns a memory error for unsupported propagator ownership, or a native
    /// error if the propagator or extractor panics.
    pub fn extract(
        &self,
        base: &OtelContext,
        carrier: &dyn Extractor,
    ) -> Result<OtelContext, NativeError> {
        catch_unwind(AssertUnwindSafe(|| {
            Ok(OtelContext::from_native(
                &self.native()?.extract_with_context(base.native(), carrier),
            ))
        }))
        .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))?
    }

    /// Extract a canonical W3C Trace Context Level 1 §3.2 `traceparent` header via this propagator.
    ///
    /// # Errors
    /// Returns [`NativeError::Parent`] if `raw` violates W3C version-`00` 55-byte lowercase wire
    /// syntax or yields an invalid `SpanContext`, or forwards any propagator failure.
    pub fn extract_traceparent(&self, raw: &str) -> Result<OtelContext, NativeError> {
        let trimmed = check_w3c_v00_traceparent(raw)?;
        let ctx = self.extract(&OtelContext::default(), &SingleTraceparent(Some(trimmed)))?;
        if !ctx.span_context().is_valid() {
            return Err(NativeError::Parent(Arc::from(
                "invalid W3C traceparent context",
            )));
        }
        Ok(ctx)
    }

    /// Inject `context` into a single canonical W3C `traceparent` header string via this propagator.
    ///
    /// # Errors
    /// Returns [`NativeError::Parent`] if the propagator produces no `traceparent` header,
    /// or forwards any propagator failure.
    pub fn inject_traceparent(&self, context: &OtelContext) -> Result<String, NativeError> {
        let mut out = TraceparentOut(None);
        self.inject(context, &mut out)?;
        out.0.ok_or_else(|| {
            NativeError::Parent(Arc::from("propagator did not emit traceparent"))
        })
    }

    #[cfg(feature = "server")]
    /// Extract native propagation context from HTTP headers through the selected carrier policy.
    pub(crate) fn extract_headers(
        &self,
        base: &OtelContext,
        headers: &http::HeaderMap,
    ) -> Result<OtelContext, NativeError> {
        if let Some(carriers) = &self.carriers {
            let mut snapshot = carriers.value().reserve()?;
            snapshot.capture_headers(headers)?;
            self.extract(base, &snapshot)
        } else {
            self.extract(base, &crate::server::HeaderExtractor::new(headers))
        }
    }
}

/// Single-header W3C `traceparent` carrier for [`Propagation::extract_traceparent`].
struct SingleTraceparent<'a>(Option<&'a str>);

impl Extractor for SingleTraceparent<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        key.eq_ignore_ascii_case("traceparent")
            .then_some(self.0)
            .flatten()
    }
    fn keys(&self) -> Vec<&str> {
        if self.0.is_some() {
            vec!["traceparent"]
        } else {
            Vec::new()
        }
    }
}

/// Single-header W3C `traceparent` injector for [`Propagation::inject_traceparent`].
struct TraceparentOut(Option<String>);

impl Injector for TraceparentOut {
    fn set(&mut self, key: &str, value: String) {
        if key.eq_ignore_ascii_case("traceparent") {
            self.0 = Some(value);
        }
    }
}

fn check_w3c_v00_traceparent(raw: &str) -> Result<&str, NativeError> {
    let s = raw.trim_matches(|c| c == ' ' || c == '\t');
    let bytes = s.as_bytes();
    if bytes.len() != 55
        || !s.starts_with("00-")
        || bytes.get(35) != Some(&b'-')
        || bytes.get(52) != Some(&b'-')
    {
        return Err(NativeError::Parent(Arc::from(
            "invalid W3C traceparent syntax",
        )));
    }
    let hex_ok = bytes.iter().enumerate().all(|(i, &b)| {
        matches!(i, 2 | 35 | 52) || b.is_ascii_digit() || (b'a'..=b'f').contains(&b)
    });
    if !hex_ok {
        return Err(NativeError::Parent(Arc::from(
            "invalid W3C traceparent hex",
        )));
    }
    Ok(s)
}

fn split_span_context(sc: &opentelemetry::trace::SpanContext) -> (u64, u64, u64, u8) {
    let tb = sc.trace_id().to_bytes();
    let hi = u64::from_be_bytes(*tb.first_chunk::<8>().unwrap_or(&[0; 8]));
    let lo = u64::from_be_bytes(*tb.last_chunk::<8>().unwrap_or(&[0; 8]));
    let sid = u64::from_be_bytes(sc.span_id().to_bytes());
    (hi, lo, sid, sc.trace_flags().to_u8())
}

/// Validate and canonicalize a W3C Trace Context Level 1 §3.2 `traceparent` header
/// via `opentelemetry_sdk::propagation::TraceContextPropagator`.
///
/// # Errors
/// Returns [`NativeError::Parent`] if `raw` fails W3C version-`00` validation.
pub fn validate_w3c_traceparent(raw: &str) -> Result<String, NativeError> {
    let trimmed = check_w3c_v00_traceparent(raw)?;
    let prop = opentelemetry_sdk::propagation::TraceContextPropagator::new();
    let ctx = prop.extract(&SingleTraceparent(Some(trimmed)));
    if !ctx.span().span_context().is_valid() {
        return Err(NativeError::Parent(Arc::from(
            "invalid W3C traceparent context",
        )));
    }
    let mut out = TraceparentOut(None);
    prop.inject_context(&ctx, &mut out);
    out.0.ok_or_else(|| {
        NativeError::Parent(Arc::from("propagator did not emit traceparent"))
    })
}

/// Parse a strict W3C Trace Context Level 1 §3.2 `traceparent` header into
/// `(trace_id_hi, trace_id_lo, span_id, trace_flags)`.
#[must_use]
pub fn parse_w3c_traceparent_ids(raw: &str) -> Option<(u64, u64, u64, u8)> {
    let trimmed = check_w3c_v00_traceparent(raw).ok()?;
    let ctx = opentelemetry_sdk::propagation::TraceContextPropagator::new()
        .extract(&SingleTraceparent(Some(trimmed)));
    let span_ref = ctx.span();
    let sc = span_ref.span_context();
    sc.is_valid().then(|| split_span_context(sc))
}

/// Core HTTP carrier; writes only propagated metadata, never request payloads.
struct CoreHeaders {
    /// Staged or captured request headers used by propagation.
    headers: effect::HttpHeadersBuilder,
    /// First retained staging failure, preventing later partial publication.
    failure: Option<effect::memory::MemoryError>,
}
impl Injector for CoreHeaders {
    /// Stage a propagation field, retaining refusal rather than partially committing the destination.
    fn set(&mut self, key: &str, value: String) {
        if self.failure.is_none()
            && let Err(error) = self.headers.insert(key, &value)
        {
            self.failure = Some(error);
        }
    }
}

/// One-way transport decorator for outbound core HTTP propagation.
///
/// Install under a poll-instrumented Effect boundary. Every send takes the native
/// context attached for the current poll; it never captures a startup thread's
/// ambient context. The original body and response owner move unchanged.
pub struct PropagatingTransport<T: HttpTransport + ?Sized> {
    /// Host-owned native transport, including its reactor and admission policy.
    transport: Arc<T>,
    /// Explicit native propagation policy for this transport.
    propagation: Propagation,
    /// Staged or captured request headers used by propagation.
    headers: effect::HttpHeadersMemory,
}

impl<T: HttpTransport + ?Sized> PropagatingTransport<T> {
    /// Retain the transport without constructing a client or runtime.
    ///
    /// # Errors
    /// Returns the actual memory refusal if header storage cannot be retained.
    pub fn new(
        transport: Arc<T>,
        propagation: Propagation,
        headers: &effect::HttpHeadersMemory,
    ) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            transport,
            propagation,
            headers: headers.try_clone()?,
        })
    }
}

impl<T: HttpTransport + ?Sized> HttpTransport for PropagatingTransport<T> {
    /// Inject at native send construction, then transfer the original future.
    /// A carrier failure is a transport defect at the core HTTP error boundary.
    fn send(
        &self,
        mut request: HttpRequest,
        cancellation: Cancellation,
        response_storage: HttpResponseStorage,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<
        TransportFuture<HttpResponse, effect::HttpTransportError>,
        effect::memory::MemoryError,
    > {
        let mut carrier = CoreHeaders {
            headers: self.headers.copy(&request.options.headers)?,
            failure: None,
        };
        if let Err(error) = self
            .propagation
            .inject_with(&mut carrier, |native, carrier| {
                let current = opentelemetry::Context::current();
                native.inject_context(&current, carrier);
            })
        {
            return match error {
                NativeError::Memory(error) => Err(error),
                error @ (NativeError::NoActiveSpan
                | NativeError::Parent(_)
                | NativeError::ProviderClosed
                | NativeError::Native(_)) => {
                    let error_future =
                        effect::PreparedTransportFuture::reserve(frames, std::future::ready)?;
                    Ok(error_future
                        .bind(Err(effect::HttpTransportError::Defect(error.into_defect()))))
                }
            };
        }
        if let Some(error) = carrier.failure {
            return Err(error);
        }
        let committed = carrier.headers.finish()?;
        request.options.headers = committed;
        self.transport
            .send(request, cancellation, response_storage, frames)
    }
}

#[cfg(test)]
/// Tests for atomic propagation-header commit and refusal behavior.
mod http_header_tests {
    use super::*;
    use effect::http::{
        HttpHeadersCapacity, HttpHeadersMemory, HttpMethod, HttpResponseMemory,
        HttpResponseMemoryCapacity,
    };
    use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::{Context, Poll, Waker};
    #[derive(Debug)]
    /// Test propagator emitting configured headers to exercise bounded carrier staging.
    struct Writer {
        /// Additional staged metadata retained with the primary signal record.
        extra: bool,
        /// Test counter of observed native callback invocations.
        calls: Arc<AtomicUsize>,
    }
    impl TextMapPropagator for Writer {
        /// Emit the propagator’s fields into the supplied injector.
        fn inject_context(&self, _: &opentelemetry::Context, injector: &mut dyn Injector) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            injector.set("original", "new".to_owned());
            if self.extra {
                injector.set("extra", "overflow".to_owned());
            }
        }
        /// Return the extracted context while preserving the caller-supplied parent context.
        fn extract_with_context(
            &self,
            base: &opentelemetry::Context,
            _: &dyn Extractor,
        ) -> opentelemetry::Context {
            base.clone()
        }
        /// List the propagation field names understood by this propagator.
        fn fields(&self) -> opentelemetry::propagation::text_map_propagator::FieldIter<'_> {
            opentelemetry::propagation::text_map_propagator::FieldIter::new(&[])
        }
    }
    /// Test HTTP transport retaining the request headers observed after propagation.
    struct Transport {
        /// Test counter of observed native callback invocations.
        calls: AtomicUsize,
    }
    impl HttpTransport for Transport {
        /// Capture or send the request after its propagation fields have been staged.
        fn send(
            &self,
            request: HttpRequest,
            _: Cancellation,
            _: HttpResponseStorage,
            frames: &effect::memory::FramePool<'static>,
        ) -> Result<TransportFuture<HttpResponse, effect::HttpTransportError>, MemoryError>
        {
            let admitted = effect::PreparedTransportFuture::reserve(frames, std::future::ready)?;
            self.calls.fetch_add(1, Ordering::SeqCst);
            assert_eq!(request.options.headers.get("original"), Some("new"));
            Ok(admitted.bind(Err(effect::HttpTransportError::Defect(
                effect::LibraryDefect::ProviderClosed.into(),
            ))))
        }
    }
    /// Prepared memory and HTTP response storage for one outbound header propagation test case.
    struct OutboundFixture {
        memory: effect::memory::PreparedMemory<'static>,
        frames: effect::memory::FramePool<'static>,
        headers: HttpHeadersMemory,
        responses: HttpResponseMemory,
        failures: effect::PreparedCleanupConfig<std::convert::Infallible>,
    }

    /// Prepare memory and HTTP response storage for one outbound header propagation test case.
    fn prepare_outbound_fixture() -> Result<OutboundFixture, Box<dyn std::error::Error>> {
        let region = RegionId(0);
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
        let frames = memory.frames(region, 16, std::alloc::Layout::from_size_align(4096, 64)?)?;
        let headers = HttpHeadersMemory::prepare(
            &memory,
            region,
            HttpHeadersCapacity {
                tables: 2,
                headers: 1,
                key_bytes: 8,
                value_bytes: 8,
            },
        )?;
        let response_headers = HttpHeadersMemory::prepare(
            &memory,
            region,
            HttpHeadersCapacity {
                tables: 1,
                headers: 1,
                key_bytes: 8,
                value_bytes: 8,
            },
        )?;
        let response_panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 16,
                bytes_per_message: Bytes::new(128),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let response_utf8 = effect::PreparedUtf8DiagnosticPool::prepare(&memory, region, 1)?;
        let bodies = effect::http::HttpBodyMemory::prepare(
            &memory,
            region,
            effect::http::HttpBodyMemoryCapacity {
                retained_bodies: 1,
                body_bytes: 256,
            },
        )?;
        let responses = HttpResponseMemory::prepare(
            &memory,
            region,
            HttpResponseMemoryCapacity {
                responses: 1,
                concurrent_reads: std::num::NonZeroUsize::MIN,
                drain_listeners: 1,
                cancellation_listeners: 1,
            },
            &response_headers,
            &response_panics,
            &response_utf8,
            &bodies,
        )?;
        let failures = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<std::convert::Infallible>::prepare(
                &memory, region, 4, 4,
            )?,
            memory.frames(
                region,
                4,
                effect::PreparedCleanupPool::<std::convert::Infallible>::frame_layout(),
            )?,
        );
        Ok(OutboundFixture {
            memory,
            frames,
            headers,
            responses,
            failures,
        })
    }

    #[test]
    /// Verify that outbound core headers commit once or refuse without changing original.
    fn outbound_core_headers_commit_once_or_refuse_without_changing_original()
    -> Result<(), Box<dyn std::error::Error>> {
        let region = RegionId(0);
        for extra in [true, false] {
            let OutboundFixture {
                memory,
                frames,
                headers,
                responses,
                failures,
            } = prepare_outbound_fixture()?;
            let mut input = headers.builder()?;
            input.insert("original", "old")?;
            let original = input.finish()?;
            let requests = effect::HttpRequestMemory::prepare(
                &memory,
                region,
                effect::HttpRequestMemoryCapacity {
                    urls: 1,
                    url_bytes: 128,
                    extension_methods: 0,
                    extension_method_bytes: 0,
                    bodies: 0,
                    body_bytes: 0,
                },
            )?;
            let request = requests.request(
                "http://fixture.invalid/propagation",
                HttpMethod::Get,
                original.try_clone()?,
                None,
            )?;
            let called = Arc::new(AtomicUsize::new(0));
            let transport = Arc::new(Transport {
                calls: AtomicUsize::new(0),
            });
            let decorated = PropagatingTransport::new(
                transport.clone(),
                Propagation::new(
                    &frames,
                    Writer {
                        extra,
                        calls: called.clone(),
                    },
                )?,
                &headers,
            )?;
            let _sealed = memory.seal();
            let storage = HttpResponseStorage::reserve(&frames, &failures, &responses)?;
            match (
                extra,
                decorated.send(request, Cancellation::try_new()?, storage, &frames),
            ) {
                (true, Err(MemoryError::NoSlot)) => (),
                (false, Ok(mut future)) => assert!(matches!(
                    Pin::new(&mut future).poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(Err(effect::HttpTransportError::Defect(_)))
                )),
                (_, Err(error)) => return Err(error.into()),
                (true, Ok(_)) => return Err("overflowed injection reached transport".into()),
            }
            assert_eq!(called.load(Ordering::SeqCst), 1);
            assert_eq!(transport.calls.load(Ordering::SeqCst), usize::from(!extra));
            assert_eq!(original.get("original"), Some("old"));
            assert_eq!(original.get("extra"), None);
            assert_eq!(
                frames.active(),
                1,
                "decorator retains its regional propagator owner"
            );
            drop(decorated);
            assert_eq!(frames.active(), 0);
            assert!(headers.builder().is_ok());
            drop(HttpResponseStorage::reserve(
                &frames, &failures, &responses,
            )?);
        }
        Ok(())
    }
}
