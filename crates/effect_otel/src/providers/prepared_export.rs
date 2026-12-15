//! Explicit SDK processor and reader limits with regional wire batch storage.

use super::{ProviderFactories, Signal};
use crate::demand::{PartitionDemand, buffer_pool_demand, frame_pool_demand};
use effect::memory::{
    Buffer, Bytes, ErasedSharedFrame, FramePool, MemoryError, PreparedMemory, RegionId, SlotPool,
};
use futures_util::FutureExt;
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{self, BatchLogProcessor, LogBatch, LogExporter};
use opentelemetry_sdk::metrics::{
    PeriodicReader, Stream, Temporality, data::ResourceMetrics, exporter::PushMetricExporter,
};
use opentelemetry_sdk::trace::{
    self, BatchSpanProcessor, Sampler, SpanData, SpanExporter, SpanLimits,
};
use std::alloc::Layout;
use std::fmt;
use std::io;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use std::time::Duration;

/// Bounded SDK payload admission checks before processor queue insertion.
mod ingress;
use ingress::CheckedProcessor;

/// Queue and batch bounds used by the locked native trace and log processors.
#[derive(Clone, Copy, Debug)]
pub struct PreparedBatchLimits {
    /// Number of native records the processor may queue before it drops arrivals.
    pub queue: NonZeroUsize,
    /// Maximum records passed to one selected encoder.
    pub batch: NonZeroUsize,
    /// Visible payload and records accepted before native queue retention.
    pub record_bytes: Bytes,
    /// Configured scheduling interval for the native processor.
    pub interval: Duration,
    /// Explicit maximum duration permitted for one batch export.
    pub max_export_timeout: Duration,
    /// Explicit maximum concurrent export operations configured for the batch processor.
    ///
    /// Note: `opentelemetry_sdk`'s `BatchLogProcessor` only exports serially, so log
    /// batch limits must select `NonZeroUsize::MIN` (`1`).
    pub max_concurrent_exports: NonZeroUsize,
}

/// Explicit limits for the selected SDK factories and interpreter access.
#[derive(Clone, Copy, Debug)]
pub struct PreparedProviderLimits {
    /// Simultaneously admitted Effectful callbacks against these providers.
    pub native_access: NonZeroUsize,
    /// Native live-span count limits for events, links and attributes.
    pub spans: SpanLimits,
    /// Native trace queue and export batch policy.
    pub traces: PreparedBatchLimits,
    /// Native log queue and export batch policy.
    pub logs: PreparedBatchLimits,
    /// Maximum depth of nested arrays and maps in a queued log record.
    pub log_nesting: u8,
    /// Native metric aggregation cardinality per selected instrument stream.
    pub metric_series: NonZeroUsize,
    /// Maximum native metric descriptors accepted in one observed export.
    pub metrics_per_export: NonZeroUsize,
    /// Period between collections by the native metric reader.
    pub metric_interval: Duration,
    /// Native metric aggregation temporality.
    pub temporality: Temporality,
}

/// Invalid selected SDK configuration, detected before starting any provider.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportConfigurationError {
    /// A native batch cannot be greater than its queue, and its cadence is positive.
    Batch(
        #[doc = "Signal whose batch configuration violated the required finite envelope."] Signal,
    ),
    /// The selected reader interval or cardinality is unsupported by the SDK.
    Metrics,
}

/// Physical region storage for encoded export bodies.
#[derive(Clone, Copy, Debug)]
pub struct PreparedExportCapacity {
    /// Number of simultaneous encoders/senders that can own actual backing.
    pub batches: NonZeroUsize,
    /// Maximum bytes held in a single encoded batch.
    pub bytes_per_batch: Bytes,
}

impl PreparedExportCapacity {
    /// Report regional batch-buffer bytes before partition allocator headers and alignment.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if batch backing
    /// cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let bytes = Layout::array::<u8>(self.bytes_per_batch.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Buffer<'static>>::storage_bytes(self.batches.get())?
            .checked_add(Bytes::new(bytes.size()).checked_mul(self.batches.get())?)
    }

    /// Include the physical frame that retains the supplied encoder and sender.
    ///
    /// # Errors
    /// Returns a layout or arithmetic refusal for batch backing or the selected
    /// encoder and sender frame.
    pub fn storage_bytes_with_callbacks<Encode, SendBatch>(
        self,
        _encode: &Encode,
        _send: &SendBatch,
    ) -> Result<Bytes, MemoryError> {
        self.storage_bytes()?.checked_add(FramePool::storage_bytes(
            1,
            Layout::new::<(Encode, SendBatch)>(),
        )?)
    }

    /// Exact callback-frame layout reserved by [`PreparedExport::prepare`] for
    /// the supplied encoder and sender closures.
    #[must_use]
    pub const fn callback_frame_layout<Encode, SendBatch>(
        _encode: &Encode,
        _send: &SendBatch,
    ) -> Layout {
        Layout::new::<(Encode, SendBatch)>()
    }

    /// Exact fresh-partition demand for batch buffers alone (excluding the
    /// encoder/sender callback frame pool).
    ///
    /// # Errors
    /// Returns a layout or arithmetic refusal if batch backing cannot be represented.
    pub fn partition_demand(self) -> Result<PartitionDemand, MemoryError> {
        buffer_pool_demand(self.batches.get(), self.bytes_per_batch)
    }

    /// Exact fresh-partition byte capacity for batch buffers alone.
    ///
    /// # Errors
    /// Returns a layout or arithmetic refusal if batch backing cannot be represented.
    pub fn partition_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.partition_bytes)
    }

    /// Exact fresh-partition demand for [`PreparedExport::prepare`], including both
    /// batch buffers and the 1-frame encoder/sender callback pool with exact
    /// region allocator headers, rounding, and alignment.
    ///
    /// # Errors
    /// Returns a layout or arithmetic refusal for batch backing or callback frame storage.
    pub fn partition_demand_with_callbacks<Encode, SendBatch>(
        self,
        encode: &Encode,
        send: &SendBatch,
    ) -> Result<PartitionDemand, MemoryError> {
        frame_pool_demand(1, Self::callback_frame_layout(encode, send))?
            .checked_add(self.partition_demand()?)
    }

    /// Exact fresh-partition byte capacity for [`PreparedExport::prepare`],
    /// including both batch buffers and the encoder/sender callback frame pool.
    ///
    /// # Errors
    /// Returns a layout or arithmetic refusal for batch backing or callback frame storage.
    pub fn partition_bytes_with_callbacks<Encode, SendBatch>(
        self,
        encode: &Encode,
        send: &SendBatch,
    ) -> Result<Bytes, MemoryError> {
        Ok(self
            .partition_demand_with_callbacks(encode, send)?
            .partition_bytes)
    }
}

/// Borrowed native data from one SDK export. The SDK keeps ownership of the
/// source records while the encoder writes into its separate prepared buffer.
pub enum PreparedExportBatch<'a> {
    /// Completed spans accepted by the configured native trace processor.
    Traces {
        /// Native span records in export order.
        records: &'a [SpanData],
        /// Resource supplied to the native exporter.
        resource: &'a Resource,
    },
    /// Logs accepted by the configured native log processor.
    Logs {
        /// Native log records in export order.
        records: LogBatch<'a>,
        /// Resource supplied to the native exporter.
        resource: &'a Resource,
    },
    /// Data collected by the configured native metric reader.
    Metrics(
        #[doc = "Borrowed resource-metric batch passed to the configured native encoder."]
        &'a ResourceMetrics,
    ),
}

/// Checked append-only byte destination for a selected telemetry encoder.
pub struct ExportBuffer<'a> {
    /// Backing bytes retained for this record, layout, or bounded output.
    bytes: &'a mut Buffer<'static>,
    /// Physical command-admission refusal retained when native work could not start.
    refusal: Option<MemoryError>,
}

impl ExportBuffer<'_> {
    /// Append atomically, remembering the first capacity refusal for the batch.
    ///
    /// # Errors
    /// Returns the first recorded capacity refusal, or records and returns a
    /// refusal if the appended bytes exceed the prepared buffer.
    pub fn extend(&mut self, bytes: &[u8]) -> Result<(), MemoryError> {
        if let Some(error) = self.refusal {
            return Err(error);
        }
        self.bytes
            .extend_from_slice(bytes)
            .inspect_err(|error| self.refusal = Some(*error))
    }
}

impl io::Write for ExportBuffer<'_> {
    /// Write the retained payload to the selected output without discarding I/O or capacity failures.
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.extend(bytes)
            .map(|()| bytes.len())
            .map_err(|_| io::ErrorKind::WriteZero.into())
    }

    /// Flush the selected output or native signal providers and retain any reported failure.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Callback encoding one admitted SDK batch into caller-provided bounded export storage.
type Encoder =
    dyn Fn(PreparedExportBatch<'_>, &mut ExportBuffer<'_>) -> OTelSdkResult + Send + Sync;
/// Callback delivering one encoded signal batch to the application-selected destination.
type Sender = dyn Fn(Signal, &[u8]) -> OTelSdkResult + Send + Sync;
/// Type-erased accessor borrowing the encoder and sender from their retained callback frame.
type ExportCallbacks = fn(&ErasedSharedFrame) -> Option<(&Encoder, &Sender)>;

#[derive(Default)]
/// Saturating counters for records and batches refused by prepared export admission.
struct Discards {
    /// Prepared record pool or retained ordered lifecycle report.
    records: AtomicUsize,
    /// Prepared slots limiting simultaneously retained native export batches.
    batches: AtomicUsize,
}

/// Regional export work shared by the selected native signal pipelines.
///
/// The caller supplies direct encoding and synchronous delivery. The sender
/// settles before returning, and any storage or retries inside it are its
/// external contract. This adapter performs one send and retains no retry queue.
pub struct PreparedExport {
    /// Backing bytes retained for this record, layout, or bounded output.
    bytes: SlotPool<'static, Buffer<'static>>,
    /// Retained application encoder and delivery callbacks.
    callbacks: ErasedSharedFrame,
    /// Type-erased callback accessor for the retained export frame.
    select_callbacks: ExportCallbacks,
    /// Discard counters for native trace records and batches.
    trace_discards: Discards,
    /// Discard counters for native log records and batches.
    log_discards: Discards,
    /// Discard counters for native metric records and batches.
    metric_discards: Discards,
}

impl PreparedExport {
    /// Provision actual export bytes before a native processor can deliver work.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, frame, or regional allocation
    /// refusal while provisioning batch buffers and callback ownership.
    pub fn prepare<Encode, SendBatch>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedExportCapacity,
        encode: Encode,
        send: SendBatch,
    ) -> Result<Self, MemoryError>
    where
        Encode: Fn(PreparedExportBatch<'_>, &mut ExportBuffer<'_>) -> OTelSdkResult
            + Send
            + Sync
            + 'static,
        SendBatch: Fn(Signal, &[u8]) -> OTelSdkResult + Send + Sync + 'static,
    {
        capacity.storage_bytes_with_callbacks(&encode, &send)?;
        let frames = memory.frames(region, 1, Layout::new::<(Encode, SendBatch)>())?;
        let callbacks = frames
            .reserve()?
            .initialize_shared((encode, send))
            .into_erased();
        Ok(Self {
            bytes: memory.buffers(region, capacity.batches.get(), capacity.bytes_per_batch)?,
            callbacks,
            select_callbacks: |callbacks| {
                let (encode, send) = callbacks.downcast_ref::<(Encode, SendBatch)>()?;
                Some((encode, send))
            },
            trace_discards: Discards::default(),
            log_discards: Discards::default(),
            metric_discards: Discards::default(),
        })
    }

    /// Select the discard counters belonging to one telemetry signal.
    const fn discards(&self, signal: Signal) -> &Discards {
        match signal {
            Signal::Traces => &self.trace_discards,
            Signal::Logs => &self.log_discards,
            Signal::Metrics => &self.metric_discards,
        }
    }

    /// Number of batches refused by this adapter. The native SDK handles its
    /// separate queue saturation independently.
    #[must_use]
    pub fn discarded_batches(&self, signal: Signal) -> usize {
        self.discards(signal).batches.load(Ordering::Relaxed)
    }

    /// Native trace/log records rejected before the SDK queues could retain them.
    #[must_use]
    pub fn discarded_records(&self, signal: Signal) -> usize {
        self.discards(signal).records.load(Ordering::Relaxed)
    }

    /// Increment the selected signal’s record-refusal counter without overflow.
    fn discard_record(&self, signal: Signal) {
        increment(&self.discards(signal).records);
    }

    /// Increment the selected signal’s batch-refusal counter without overflow.
    fn discard_batch(&self, signal: Signal) {
        increment(&self.discards(signal).batches);
    }

    /// Admit and deliver an SDK batch through the selected prepared export callbacks.
    fn export(
        &self,
        signal: Signal,
        batch: PreparedExportBatch<'_>,
        records: usize,
        limit: NonZeroUsize,
    ) -> OTelSdkResult {
        if records > limit.get() {
            self.discard_batch(signal);
            return Err(OTelSdkError::InternalFailure(format!(
                "prepared {signal:?} export batch exceeded record limit ({records} > {})",
                limit.get()
            )));
        }
        let Some((encode, send)) = (self.select_callbacks)(&self.callbacks) else {
            self.discard_batch(signal);
            return Err(OTelSdkError::InternalFailure(format!(
                "prepared {signal:?} export callbacks unavailable"
            )));
        };
        let mut bytes = match self.bytes.checkout() {
            Ok(bytes) => bytes,
            Err(error) => {
                self.discard_batch(signal);
                return Err(OTelSdkError::InternalFailure(format!(
                    "prepared {signal:?} export buffer checkout refused: {error}"
                )));
            }
        };
        bytes.clear();
        let mut writer = ExportBuffer {
            bytes: &mut bytes,
            refusal: None,
        };
        let outcome = catch_unwind(AssertUnwindSafe(|| encode(batch, &mut writer)));
        if let Some(error) = writer.refusal {
            self.discard_batch(signal);
            return Err(OTelSdkError::InternalFailure(format!(
                "prepared {signal:?} export buffer write refused: {error}"
            )));
        }
        match outcome {
            Ok(result) => result?,
            Err(panic) => {
                let defect = effect::Defect::from_panic(panic);
                self.discard_batch(signal);
                return Err(OTelSdkError::InternalFailure(format!(
                    "prepared {signal:?} export encoder panicked: {}",
                    defect.message()
                )));
            }
        }
        match catch_unwind(AssertUnwindSafe(|| send(signal, bytes.as_slice()))) {
            Ok(result) => result,
            Err(panic) => {
                let defect = effect::Defect::from_panic(panic);
                self.discard_batch(signal);
                Err(OTelSdkError::InternalFailure(format!(
                    "prepared {signal:?} export sender panicked: {}",
                    defect.message()
                )))
            }
        }
    }
}

/// Increment an atomic discard counter while saturating at the largest representable value.
fn increment(counter: &AtomicUsize) {
    let _ = counter.try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
        Some(count.saturating_add(1))
    });
}

/// SDK-facing exporter retaining prepared export admission and resource metadata.
struct SdkExport {
    /// Wrapped native capability retained by this adapter.
    inner: Arc<PreparedExport>,
    /// Prepared record pool or retained ordered lifecycle report.
    records: NonZeroUsize,
    /// Metric aggregation temporality selected by this export configuration.
    temporality: Temporality,
    /// Native OpenTelemetry resource attached to exported batches.
    resource: Resource,
}

impl fmt::Debug for SdkExport {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("SdkExport")
            .field("records", &self.records)
            .finish_non_exhaustive()
    }
}

impl SpanExporter for SdkExport {
    /// Admit and deliver an SDK batch through the selected prepared export callbacks.
    fn export(
        &self,
        spans: Vec<SpanData>,
    ) -> impl std::future::Future<Output = OTelSdkResult> + Send {
        std::future::ready(spans).map(move |spans| {
            self.inner.export(
                Signal::Traces,
                PreparedExportBatch::Traces {
                    records: &spans,
                    resource: &self.resource,
                },
                spans.len(),
                self.records,
            )
        })
    }

    /// Replace the resource metadata associated with later SDK exports.
    fn set_resource(&mut self, resource: &Resource) {
        self.resource = resource.clone();
    }
}

impl LogExporter for SdkExport {
    /// Admit and deliver an SDK batch through the selected prepared export callbacks.
    fn export(
        &self,
        logs: LogBatch<'_>,
    ) -> impl std::future::Future<Output = OTelSdkResult> + Send {
        std::future::ready(logs).map(move |logs| {
            let count = logs
                .iter()
                .take(self.records.get().saturating_add(1))
                .count();
            self.inner.export(
                Signal::Logs,
                PreparedExportBatch::Logs {
                    records: logs,
                    resource: &self.resource,
                },
                count,
                self.records,
            )
        })
    }

    /// Replace the resource metadata associated with later SDK exports.
    fn set_resource(&mut self, resource: &Resource) {
        self.resource = resource.clone();
    }
}

impl PushMetricExporter for SdkExport {
    /// Admit and deliver an SDK batch through the selected prepared export callbacks.
    fn export(
        &self,
        metrics: &ResourceMetrics,
    ) -> impl std::future::Future<Output = OTelSdkResult> + Send {
        std::future::ready(metrics).map(move |metrics| {
            let count = metrics
                .scope_metrics()
                .flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics)
                .take(self.records.get().saturating_add(1))
                .count();
            self.inner.export(
                Signal::Metrics,
                PreparedExportBatch::Metrics(metrics),
                count,
                self.records,
            )
        })
    }

    /// Flush the wrapped SDK component or acknowledge the synchronous export boundary.
    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    /// Apply the SDK shutdown boundary using the supplied timeout where supported.
    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        Ok(())
    }

    /// Select the metric exporter’s aggregation temporality.
    fn temporality(&self) -> Temporality {
        self.temporality
    }
}

impl ProviderFactories {
    /// Select the locked SDK's bounded trace/log processors and metric reader
    /// with a prepared encoder and sender. Configuration is validated eagerly;
    /// the actual SDK providers and their native workers still start lazily.
    /// Borrowed SDK handles remain an explicit native interoperation boundary.
    ///
    /// # Errors
    /// Returns a batch configuration error for unsupported trace or log limits,
    /// or a metrics configuration error for unsupported interval or series limits.
    pub fn prepared_export(
        limits: PreparedProviderLimits,
        resource: Resource,
        sampler: Sampler,
        export: Arc<PreparedExport>,
    ) -> Result<Self, ExportConfigurationError> {
        for (signal, batch) in [(Signal::Traces, limits.traces), (Signal::Logs, limits.logs)] {
            if batch.batch > batch.queue
                || batch.interval.is_zero()
                || batch.max_export_timeout.is_zero()
                || batch.record_bytes.get() == 0
            {
                return Err(ExportConfigurationError::Batch(signal));
            }
        }
        if limits.logs.max_concurrent_exports != NonZeroUsize::MIN {
            return Err(ExportConfigurationError::Batch(Signal::Logs));
        }
        if limits.metric_interval.is_zero() || limits.metric_series.get() == usize::MAX {
            return Err(ExportConfigurationError::Metrics);
        }
        let trace_resource = resource.clone();
        let metric_resource = resource.clone();
        let trace_export = Arc::clone(&export);
        let metric_export = Arc::clone(&export);
        let factories = Self::new(
            effect::AdmissionCapacity::Bounded(limits.native_access),
            move |builder| {
                let configuration = trace::BatchConfigBuilder::default()
                    .with_max_queue_size(limits.traces.queue.get())
                    .with_max_export_batch_size(limits.traces.batch.get())
                    .with_scheduled_delay(limits.traces.interval)
                    .with_max_export_timeout(limits.traces.max_export_timeout)
                    .with_max_concurrent_exports(limits.traces.max_concurrent_exports.get())
                    .build();
                let processor = BatchSpanProcessor::builder(SdkExport {
                    inner: Arc::clone(&trace_export),
                    records: limits.traces.batch,
                    temporality: limits.temporality,
                    resource: trace_resource.clone(),
                })
                .with_batch_config(configuration)
                .build();
                Ok(builder
                    .with_resource(trace_resource.clone())
                    .with_sampler(sampler.clone())
                    .with_span_limits(limits.spans)
                    .with_span_processor(CheckedProcessor {
                        processor,
                        export: Arc::clone(&trace_export),
                        record_bytes: limits.traces.record_bytes,
                        log_depth: 0,
                    })
                    .build())
            },
            move |builder| {
                let reader = PeriodicReader::builder(SdkExport {
                    inner: Arc::clone(&metric_export),
                    records: limits.metrics_per_export,
                    temporality: limits.temporality,
                    resource: metric_resource.clone(),
                })
                .with_interval(limits.metric_interval)
                .build();
                Ok(builder
                    .with_resource(metric_resource.clone())
                    .with_reader(reader)
                    .with_view(move |_| {
                        // The only parameter that can invalidate this builder
                        // is the cardinality, validated above.
                        Stream::builder()
                            .with_cardinality_limit(limits.metric_series.get())
                            .build()
                            .ok()
                    })
                    .build())
            },
            move |builder| {
                let configuration = logs::BatchConfigBuilder::default()
                    .with_max_queue_size(limits.logs.queue.get())
                    .with_max_export_batch_size(limits.logs.batch.get())
                    .with_scheduled_delay(limits.logs.interval)
                    .with_max_export_timeout(limits.logs.max_export_timeout)
                    .build();
                let processor = BatchLogProcessor::builder(SdkExport {
                    inner: Arc::clone(&export),
                    records: limits.logs.batch,
                    temporality: limits.temporality,
                    resource: resource.clone(),
                })
                .with_batch_config(configuration)
                .build();
                Ok(builder
                    .with_resource(resource.clone())
                    .with_log_processor(CheckedProcessor {
                        processor,
                        export: Arc::clone(&export),
                        record_bytes: limits.logs.record_bytes,
                        log_depth: limits.log_nesting,
                    })
                    .build())
            },
        );
        Ok(factories)
    }
}

#[cfg(test)]
mod export_tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition};
    use opentelemetry_sdk::Resource;
    use opentelemetry_sdk::trace::{Sampler, SpanLimits};
    use std::sync::atomic::{AtomicBool, Ordering};

    fn test_memory(
        bytes: usize,
    ) -> Result<(effect::memory::PreparedMemory<'static>, RegionId), MemoryError> {
        let region = RegionId::named("export-unit-test");
        let cap = Bytes::new(bytes);
        let memory = MemoryPlan::new(
            cap,
            &[Partition {
                id: region,
                capacity: cap,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        Ok((memory, region))
    }

    #[test]
    fn prepared_export_returns_errors_and_counts_discards_on_refusal_and_panics()
    -> Result<(), Box<dyn std::error::Error>> {
        let resource = Resource::builder_empty().build();
        let (memory, region) = test_memory(128 * 1024)?;

        // 1. Buffer write refusal returns Err(InternalFailure) and increments discarded_batches.
        let overflow_export = PreparedExport::prepare(
            &memory,
            region,
            PreparedExportCapacity {
                batches: NonZeroUsize::MIN,
                bytes_per_batch: Bytes::new(2),
            },
            |_, writer| {
                let _ = writer.extend(b"too-wide");
                Ok(())
            },
            |_, _| Ok(()),
        )?;
        let result = overflow_export.export(
            Signal::Traces,
            PreparedExportBatch::Traces {
                records: &[],
                resource: &resource,
            },
            1,
            NonZeroUsize::MIN,
        );
        assert!(matches!(result, Err(OTelSdkError::InternalFailure(_))));
        assert_eq!(overflow_export.discarded_batches(Signal::Traces), 1);

        // 2. Record-count overflow returns Err(InternalFailure) and increments discarded_batches.
        let limit_result = overflow_export.export(
            Signal::Logs,
            PreparedExportBatch::Traces {
                records: &[],
                resource: &resource,
            },
            2,
            NonZeroUsize::MIN,
        );
        assert!(matches!(
            limit_result,
            Err(OTelSdkError::InternalFailure(_))
        ));
        assert_eq!(overflow_export.discarded_batches(Signal::Logs), 1);

        // 3. Encoder panic returns Err(InternalFailure) and increments discarded_batches.
        let encode_panic_export = PreparedExport::prepare(
            &memory,
            region,
            PreparedExportCapacity {
                batches: NonZeroUsize::MIN,
                bytes_per_batch: Bytes::new(16),
            },
            |_, _| std::panic::resume_unwind(Box::new("encoder fault")),
            |_, _| Ok(()),
        )?;
        let encode_result = encode_panic_export.export(
            Signal::Traces,
            PreparedExportBatch::Traces {
                records: &[],
                resource: &resource,
            },
            1,
            NonZeroUsize::MIN,
        );
        assert!(matches!(
            encode_result,
            Err(OTelSdkError::InternalFailure(_))
        ));
        assert_eq!(encode_panic_export.discarded_batches(Signal::Traces), 1);

        // 4. Sender panic returns Err(InternalFailure) and increments discarded_batches.
        let sent = Arc::new(AtomicBool::new(false));
        let sent_flag = Arc::clone(&sent);
        let send_panic_export = PreparedExport::prepare(
            &memory,
            region,
            PreparedExportCapacity {
                batches: NonZeroUsize::MIN,
                bytes_per_batch: Bytes::new(16),
            },
            |_, writer| {
                writer
                    .extend(b"ok")
                    .map_err(|error| OTelSdkError::InternalFailure(error.to_string()))
            },
            move |_, _| {
                sent_flag.store(true, Ordering::SeqCst);
                std::panic::resume_unwind(Box::new("sender fault"))
            },
        )?;
        let send_result = send_panic_export.export(
            Signal::Traces,
            PreparedExportBatch::Traces {
                records: &[],
                resource: &resource,
            },
            1,
            NonZeroUsize::MIN,
        );
        assert!(sent.load(Ordering::SeqCst));
        assert!(matches!(send_result, Err(OTelSdkError::InternalFailure(_))));
        assert_eq!(send_panic_export.discarded_batches(Signal::Traces), 1);
        Ok(())
    }

    #[test]
    fn prepared_export_rejects_invalid_batch_timeout_and_log_concurrency()
    -> Result<(), Box<dyn std::error::Error>> {
        let resource = Resource::builder_empty().build();
        let (memory, region) = test_memory(128 * 1024)?;
        let export = Arc::new(PreparedExport::prepare(
            &memory,
            region,
            PreparedExportCapacity {
                batches: NonZeroUsize::MIN,
                bytes_per_batch: Bytes::new(16),
            },
            |_, _| Ok(()),
            |_, _| Ok(()),
        )?);
        let valid_batch = PreparedBatchLimits {
            queue: NonZeroUsize::MIN.saturating_add(1),
            batch: NonZeroUsize::MIN,
            record_bytes: Bytes::new(256),
            interval: Duration::from_secs(1),
            max_export_timeout: Duration::from_secs(5),
            max_concurrent_exports: NonZeroUsize::MIN,
        };
        let zero_timeout_traces = PreparedProviderLimits {
            native_access: NonZeroUsize::MIN,
            spans: SpanLimits::default(),
            traces: PreparedBatchLimits {
                max_export_timeout: Duration::ZERO,
                ..valid_batch
            },
            logs: valid_batch,
            log_nesting: 2,
            metric_series: NonZeroUsize::MIN,
            metrics_per_export: NonZeroUsize::MIN,
            metric_interval: Duration::from_secs(5),
            temporality: Temporality::Cumulative,
        };
        assert_eq!(
            ProviderFactories::prepared_export(
                zero_timeout_traces,
                resource.clone(),
                Sampler::AlwaysOn,
                Arc::clone(&export),
            )
            .err(),
            Some(ExportConfigurationError::Batch(Signal::Traces))
        );

        let concurrent_logs = PreparedProviderLimits {
            native_access: NonZeroUsize::MIN,
            spans: SpanLimits::default(),
            traces: valid_batch,
            logs: PreparedBatchLimits {
                max_concurrent_exports: NonZeroUsize::MIN.saturating_add(1),
                ..valid_batch
            },
            log_nesting: 2,
            metric_series: NonZeroUsize::MIN,
            metrics_per_export: NonZeroUsize::MIN,
            metric_interval: Duration::from_secs(5),
            temporality: Temporality::Cumulative,
        };
        assert_eq!(
            ProviderFactories::prepared_export(
                concurrent_logs,
                resource,
                Sampler::AlwaysOn,
                export,
            )
            .err(),
            Some(ExportConfigurationError::Batch(Signal::Logs))
        );
        Ok(())
    }
}
