//! Borrowed checks before the native batch processors take record ownership.

use super::{PreparedExport, Signal};
use effect::memory::Bytes;
use opentelemetry::logs::{AnyValue, Severity};
use opentelemetry::trace::{SpanContext, Status};
use opentelemetry::{Array, Context, InstrumentationScope, KeyValue, Value};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::OTelSdkResult;
use opentelemetry_sdk::logs::{BatchLogProcessor, LogProcessor, SdkLogRecord};
use opentelemetry_sdk::trace::{BatchSpanProcessor, Span, SpanData, SpanProcessor};
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

/// SDK processor wrapper refusing payloads outside the prepared export ingress envelope.
pub(super) struct CheckedProcessor<P> {
    /// Wrapped SDK processor receiving only payloads accepted by ingress checks.
    pub(super) processor: P,
    /// Shared prepared export admission and callback capability.
    pub(super) export: Arc<PreparedExport>,
    /// Maximum packed byte demand permitted for one signal record.
    pub(super) record_bytes: Bytes,
    /// Maximum nested native log-body depth admitted by ingress checks.
    pub(super) log_depth: u8,
}

impl<P> fmt::Debug for CheckedProcessor<P> {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("CheckedProcessor")
            .field("record_bytes", &self.record_bytes)
            .finish_non_exhaustive()
    }
}

impl SpanProcessor for CheckedProcessor<BatchSpanProcessor> {
    /// Forward span-start notification to the selected SDK processor.
    fn on_start(&self, span: &mut Span, parent: &Context) {
        self.processor.on_start(span, parent);
    }

    /// Validate the completed span against ingress limits before forwarding it to the processor queue.
    fn on_end(&self, span: SpanData) {
        if Remaining(self.record_bytes.get()).span(&span) {
            self.processor.on_end(span);
        } else {
            self.export.discard_record(Signal::Traces);
        }
    }

    /// Flush the wrapped SDK component or acknowledge the synchronous export boundary.
    fn force_flush(&self) -> OTelSdkResult {
        self.processor.force_flush()
    }

    /// Apply the SDK shutdown boundary using the supplied timeout where supported.
    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.processor.shutdown_with_timeout(timeout)
    }

    /// Replace the resource metadata associated with later SDK exports.
    fn set_resource(&mut self, resource: &Resource) {
        self.processor.set_resource(resource);
    }
}

impl LogProcessor for CheckedProcessor<BatchLogProcessor> {
    /// Commit successfully staged fields to the destination, or forward the native log record to the wrapped processor.
    fn emit(&self, record: &mut SdkLogRecord, scope: &InstrumentationScope) {
        if Remaining(self.record_bytes.get()).log(record, scope, self.log_depth) {
            self.processor.emit(record, scope);
        } else {
            self.export.discard_record(Signal::Logs);
        }
    }

    /// Flush the wrapped SDK component or acknowledge the synchronous export boundary.
    fn force_flush(&self) -> OTelSdkResult {
        self.processor.force_flush()
    }

    /// Apply the SDK shutdown boundary using the supplied timeout where supported.
    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.processor.shutdown_with_timeout(timeout)
    }

    /// Delegate native log event filtering to the wrapped SDK processor.
    fn event_enabled(&self, level: Severity, target: &str, name: Option<&str>) -> bool {
        self.processor.event_enabled(level, target, name)
    }

    /// Replace the resource metadata associated with later SDK exports.
    fn set_resource(&mut self, resource: &Resource) {
        self.processor.set_resource(resource);
    }
}

/// Count inline records, visible vector reserves, and exposed text/payload
/// lengths. Private SDK allocations and allocator rounding are external.
struct Remaining(#[doc = "Unconsumed bytes available in the native ingress envelope."] usize);

impl Remaining {
    /// Deduct byte demand from the remaining ingress envelope, refusing checked subtraction overflow.
    const fn charge(&mut self, bytes: usize) -> bool {
        let Some(remaining) = self.0.checked_sub(bytes) else {
            return false;
        };
        self.0 = remaining;
        true
    }

    /// Charge collection backing capacity against the remaining native ingress envelope.
    fn items<T>(&mut self, values: &Vec<T>) -> bool {
        values
            .capacity()
            .checked_mul(std::mem::size_of::<T>())
            .is_some_and(|bytes| self.charge(bytes))
    }

    /// Borrow the active bounded text builder from its selected ownership backing.
    fn text(&mut self, text: Option<&str>) -> bool {
        self.charge(text.map_or(0, str::len))
    }

    /// Charge the span context’s retained trace-state text against the ingress envelope.
    fn context(&mut self, context: &SpanContext) -> bool {
        context.trace_state().into_iter().all(|(name, value)| {
            self.charge(std::mem::size_of::<(String, String)>())
                && self.charge(name.len())
                && self.charge(value.len())
        })
    }

    /// Charge the retained key and scalar or array payload of one native attribute.
    fn attribute(&mut self, attribute: &KeyValue) -> bool {
        self.charge(attribute.key.as_str().len())
            && match &attribute.value {
                Value::Bool(_) | Value::I64(_) | Value::F64(_) => true,
                Value::String(value) => self.charge(value.as_str().len()),
                Value::Array(values) => match values {
                    Array::Bool(values) => self.items(values),
                    Array::I64(values) => self.items(values),
                    Array::F64(values) => self.items(values),
                    Array::String(values) => {
                        self.items(values)
                            && values.iter().all(|value| self.charge(value.as_str().len()))
                    }
                    _ => false,
                },
                _ => false,
            }
    }

    /// Borrow admitted native attributes or charge the complete SDK attribute collection at ingress.
    fn attributes(&mut self, attributes: &Vec<KeyValue>) -> bool {
        self.items(attributes) && attributes.iter().all(|attribute| self.attribute(attribute))
    }

    /// Charge instrumentation-scope identity, version, schema URL, and attributes.
    fn scope(&mut self, scope: &InstrumentationScope) -> bool {
        self.charge(scope.name().len())
            && self.text(scope.version())
            && self.text(scope.schema_url())
            && scope.attributes().all(|attribute| {
                self.charge(std::mem::size_of::<KeyValue>()) && self.attribute(attribute)
            })
    }

    /// Check the full completed-span payload, including attributes, events, and links, against the envelope.
    fn span(&mut self, span: &SpanData) -> bool {
        let description = match &span.status {
            Status::Unset | Status::Ok => None,
            Status::Error { description } => Some(description.as_ref()),
        };
        self.charge(std::mem::size_of::<SpanData>())
            && self.charge(span.name.len())
            && self.text(description)
            && self.context(&span.span_context)
            && self.scope(&span.instrumentation_scope)
            && self.attributes(&span.attributes)
            && self.items(&span.events.events)
            && span
                .events
                .iter()
                .all(|event| self.charge(event.name.len()) && self.attributes(&event.attributes))
            && self.items(&span.links.links)
            && span
                .links
                .iter()
                .all(|link| self.context(&link.span_context) && self.attributes(&link.attributes))
    }

    /// Check a native log record and instrumentation scope against the envelope and depth limit.
    fn log(&mut self, record: &SdkLogRecord, scope: &InstrumentationScope, depth: u8) -> bool {
        self.charge(std::mem::size_of::<SdkLogRecord>())
            && self.scope(scope)
            && self.text(record.event_name())
            && self.text(record.target().map(AsRef::as_ref))
            && self.text(record.severity_text())
            && record
                .body()
                .is_none_or(|value| self.log_value(value, depth))
            && record.attributes_iter().all(|(key, value)| {
                self.charge(std::mem::size_of::<(opentelemetry::Key, AnyValue)>())
                    && self.charge(key.as_str().len())
                    && self.log_value(value, depth)
            })
    }

    /// Charge nested native log values while enforcing the recursion-depth envelope.
    fn log_value(&mut self, value: &AnyValue, depth: u8) -> bool {
        match value {
            AnyValue::Boolean(_) | AnyValue::Int(_) | AnyValue::Double(_) => true,
            AnyValue::String(value) => self.charge(value.as_str().len()),
            AnyValue::Bytes(values) => self.items(values),
            AnyValue::ListAny(values) => depth.checked_sub(1).is_some_and(|depth| {
                self.items(values) && values.iter().all(|child| self.log_value(child, depth))
            }),
            AnyValue::Map(values) => depth.checked_sub(1).is_some_and(|depth| {
                values
                    .capacity()
                    .checked_mul(std::mem::size_of::<(opentelemetry::Key, AnyValue)>())
                    .is_some_and(|bytes| self.charge(bytes))
                    && values.iter().all(|(key, child)| {
                        self.charge(key.as_str().len()) && self.log_value(child, depth)
                    })
            }),
            // The SDK's value types are non-exhaustive.
            _ => false,
        }
    }
}
