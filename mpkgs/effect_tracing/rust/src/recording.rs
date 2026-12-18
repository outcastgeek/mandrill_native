//! Built-in zero-allocation recording `tracing::Subscriber` for contract verification.
//!
//! Performs ZERO heap allocations on `new_span`, `record`, `event`, `enter`, `exit`,
//! `clone_span`, and `try_close`, enabling strict hot-path allocation verification from
//! both Rust unit tests and Mojo runtime test binaries.
//!
//! Strictly isolated from production `TRACING_DISPATCH_NONE` and `TRACING_DISPATCH_CUSTOM`
//! paths: this module carries ZERO `tracing_subscriber` dependency and is never instantiated
//! unless the caller explicitly selects `TRACING_DISPATCH_RECORDING_TEST` /
//! `TracingBridgeHandle::from_recording_dispatch`.

use crate::abi::CTracingRecordingStats;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tracing::span::{Attributes, Id, Record};

/// Atomic counters observed by [`RecordingSubscriber`].
#[derive(Default)]
pub struct RecordingCounters {
    /// Total spans created via `new_span`.
    pub spans_created: AtomicU64,
    /// Total spans closed via `try_close`.
    pub spans_closed: AtomicU64,
    /// Total span field updates recorded via `record`.
    pub span_records: AtomicU64,
    /// Total log events observed via `event`.
    pub events_emitted: AtomicU64,
    /// Total `DEBUG` and `TRACE` events observed.
    pub events_debug: AtomicU64,
    /// Total `INFO` events observed.
    pub events_info: AtomicU64,
    /// Total `WARN` events observed.
    pub events_warn: AtomicU64,
    /// Total `ERROR` events observed.
    pub events_error: AtomicU64,
    /// Total explicit parent links observed on spans and events.
    pub parent_links_observed: AtomicU64,
}

impl RecordingCounters {
    /// Snapshot atomic counters into a C-ABI [`CTracingRecordingStats`] record.
    #[must_use]
    pub fn snapshot(&self) -> CTracingRecordingStats {
        CTracingRecordingStats {
            spans_created: self.spans_created.load(Ordering::SeqCst),
            spans_closed: self.spans_closed.load(Ordering::SeqCst),
            span_records: self.span_records.load(Ordering::SeqCst),
            events_emitted: self.events_emitted.load(Ordering::SeqCst),
            events_debug: self.events_debug.load(Ordering::SeqCst),
            events_info: self.events_info.load(Ordering::SeqCst),
            events_warn: self.events_warn.load(Ordering::SeqCst),
            events_error: self.events_error.load(Ordering::SeqCst),
            parent_links_observed: self.parent_links_observed.load(Ordering::SeqCst),
        }
    }
}

/// Non-allocating `tracing::Subscriber` counting spans, finishes, parent links, and log events.
pub struct RecordingSubscriber {
    counters: Arc<RecordingCounters>,
}

impl RecordingSubscriber {
    /// Create a fresh recording dispatch paired with its shared atomic counters.
    #[must_use]
    pub fn new_dispatch() -> (tracing::Dispatch, Arc<RecordingCounters>) {
        let counters = Arc::new(RecordingCounters::default());
        let dispatch = tracing::Dispatch::new(Self {
            counters: Arc::clone(&counters),
        });
        (dispatch, counters)
    }
}

impl tracing::Subscriber for RecordingSubscriber {
    fn register_callsite(
        &self,
        _metadata: &'static tracing::Metadata<'static>,
    ) -> tracing::subscriber::Interest {
        tracing::subscriber::Interest::sometimes()
    }

    fn enabled(&self, _metadata: &tracing::Metadata<'_>) -> bool {
        true
    }

    fn new_span(&self, span: &Attributes<'_>) -> Id {
        if span.parent().is_some() {
            self.counters
                .parent_links_observed
                .fetch_add(1, Ordering::SeqCst);
        }
        let next = self.counters.spans_created.fetch_add(1, Ordering::SeqCst) + 1;
        Id::from_u64(next)
    }

    fn record(&self, _span: &Id, _values: &Record<'_>) {
        self.counters.span_records.fetch_add(1, Ordering::SeqCst);
    }

    fn record_follows_from(&self, _span: &Id, _follows: &Id) {}

    fn event(&self, event: &tracing::Event<'_>) {
        self.counters.events_emitted.fetch_add(1, Ordering::SeqCst);
        if event.parent().is_some() {
            self.counters
                .parent_links_observed
                .fetch_add(1, Ordering::SeqCst);
        }
        match *event.metadata().level() {
            tracing::Level::DEBUG | tracing::Level::TRACE => {
                self.counters.events_debug.fetch_add(1, Ordering::SeqCst);
            }
            tracing::Level::INFO => {
                self.counters.events_info.fetch_add(1, Ordering::SeqCst);
            }
            tracing::Level::WARN => {
                self.counters.events_warn.fetch_add(1, Ordering::SeqCst);
            }
            tracing::Level::ERROR => {
                self.counters.events_error.fetch_add(1, Ordering::SeqCst);
            }
        }
    }

    fn enter(&self, _span: &Id) {}

    fn exit(&self, _span: &Id) {}

    fn try_close(&self, _id: Id) -> bool {
        self.counters.spans_closed.fetch_add(1, Ordering::SeqCst);
        true
    }
}
