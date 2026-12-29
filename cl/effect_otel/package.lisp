;;;; cl/effect_otel/package.lisp
;;;;
;;;; Package definitions for `#:effect-otel-internal` (Layer-2 CL-level host
;;;; re-exports over `mandrill-ffi` for Layer-3 `cl/mer/`) and `#:effect-otel`
;;;; (public Coalton 0.2 package unifying `crates/effect_otel` and `crates/effect_tracing`
;;;; under ONE univocal observability vocabulary).

(defpackage #:effect-otel-internal
  (:use #:cl)
  (:import-from #:mandrill-ffi
   #:budget-config-otel-bytes
   #:budget-config-tracing-bytes
   #:otel-configure-runtime
   #:otel-configure-tracing
   #:otel-shutdown-providers
   #:otel-export-snapshot
   #:+default-otel-shutdown-budget-ms+
   #:+default-otel-batch-queue+
   #:+default-otel-batch-size+
   #:+default-otel-record-bytes+
   #:+default-otel-max-concurrent-exports+
   #:+default-otel-metric-interval-ms+
   #:+default-otel-metric-series+)
  (:export
   #:budget-config-otel-bytes
   #:budget-config-tracing-bytes
   #:otel-configure-runtime
   #:otel-configure-tracing
   #:otel-shutdown-providers
   #:otel-export-snapshot
   #:make-cl-otlp-event-handler
   #:+default-otel-shutdown-budget-ms+
   #:+default-otel-batch-queue+
   #:+default-otel-batch-size+
   #:+default-otel-record-bytes+
   #:+default-otel-max-concurrent-exports+
   #:+default-otel-metric-interval-ms+
   #:+default-otel-metric-series+))

(defpackage #:effect-otel
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt  #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:fk  #:mandrill-formal-kernels)
   (#:str #:coalton/string))
  (:export
   ;; Standalone OTel capability environment (`HasRuntime`, `HasOtel`, `HasTracing`, `HasMetrics`, `HasCancellation`)
   #:OtelRuntimeEnv
   #:make-otel-runtime-env

   ;; Span kinds, log levels, span status, log routing, exporters, metrics, & latency units (`otel.lisp`)
   #:OtelSpanKind
   #:SpanInternal
   #:SpanServer
   #:SpanClient
   #:SpanProducer
   #:SpanConsumer
   #:otel-span-kind-code
   #:otel-span-kind-from-code
   #:OtelLogLevel
   #:OtelLogTrace
   #:OtelLogDebug
   #:OtelLogInfo
   #:OtelLogWarn
   #:OtelLogError
   #:otel-log-level-name
   #:otel-log-level-from-string
   #:otel-log-level-code
   #:otel-log-level-from-code
   #:OtelSpanStatus
   #:SpanStatusOk
   #:SpanStatusError
   #:otel-span-status-code
   #:otel-span-status-from-code
   #:OtelLogRouting
   #:LogRoutingNativeEventsAsLogs
   #:LogRoutingEffectLogsOnly
   #:otel-log-routing-name
   #:otel-log-routing-from-string
   #:otel-log-routing-code
   #:otel-log-routing-from-code
   #:OtelExporterKind
   #:ExporterRingOnly
   #:ExporterConsole
   #:ExporterJson
   #:ExporterOtlp
   #:otel-exporter-kind-name
   #:otel-exporter-kind-from-string
   #:otel-exporter-kind-code
   #:otel-exporter-kind-from-code
   #:OtelLatencyUnit
   #:LatencyNs
   #:LatencyUs
   #:LatencyMs
   #:LatencySecs
   #:otel-latency-unit-name
   #:otel-latency-unit-from-string
   #:otel-latency-unit-code
   #:otel-latency-unit-from-code
   #:OtelMetricKind
   #:MetricCounterU64
   #:MetricUpDownI64
   #:MetricGaugeI64
   #:MetricGaugeF64
   #:MetricHistogramF64
   #:MetricLatencyMs
   #:otel-metric-kind-code
   #:otel-metric-kind-from-code

   ;; Runtime telemetry & tracing options (`otel.lisp`)
   #:OtelRuntimeConfig
   #:otel-config
   #:validate-otel-config
   #:otel-config-service-name
   #:otel-config-filter-directives
   #:otel-config-otlp-endpoint
   #:otel-config-log-routing
   #:otel-config-exporter-kind
   #:otel-config-shutdown-budget-ms
   #:otel-config-batch-queue
   #:otel-config-batch-size
   #:otel-config-trace-event-ring?
   #:otel-config-console-output?
   #:otel-config-json-format?
   #:otel-config-flush-before-shutdown?
   #:OtelTracingOptions
   #:otel-tracing-options
   #:otel-tracing-options-filter
   #:otel-tracing-options-trace-event-ring?
   #:otel-tracing-options-console-output?
   #:otel-tracing-options-json-format?
   #:InFlightOpRecord
   #:inflight-op-id
   #:inflight-op-subsystem
   #:inflight-op-label
   #:inflight-op-resource-id
   #:inflight-op-age-ms
   #:inflight-op-trace-id
   #:inflight-op-span-id

   ;; W3C Trace Context Level 1 propagation & attributes (`otel.lisp`)
   #:TraceContext
   #:trace-context-trace-id-hi
   #:trace-context-trace-id-lo
   #:trace-context-span-id
   #:trace-context-traceparent
   #:trace-context-present?
   #:trace-context-trace-id-hex
   #:trace-context-span-id-hex
   #:trace-context-header
   #:trace-context-http-header
   #:traceparent-header-name
   #:validate-traceparent
   #:OtelAttribute
   #:make-otel-attr
   #:otel-attrs
   #:otel-attr-bool
   #:otel-attr-i64
   #:otel-attr-u64
   #:otel-attr-key
   #:otel-attr-value

   ;; Span options, live spans, & deterministic 5-channel `Exit` brackets (`otel.lisp`)
   #:OtelSpanOptions
   #:span-opts
   #:otel-span-options-name
   #:otel-span-options-parent
   #:otel-span-options-kind
   #:otel-span-options-log-level
   #:OtelSpan
   #:otel-span-handle
   #:otel-span-name
   #:otel-span-kind
   #:otel-span-log-level
   #:otel-span-trace-id-hi
   #:otel-span-trace-id-lo
   #:otel-span-id
   #:otel-span-correlated?
   #:otel-span-start
   #:otel-span-set-attr
   #:otel-span-set-attr-bool
   #:otel-span-set-attr-i64
   #:otel-span-set-attr-f64
   #:otel-span-set-attrs
   #:otel-span-set-status
   #:otel-span-add-link
   #:otel-span-add-event
   #:otel-span-traceparent
   #:otel-span-context
   #:otel-span-end
   #:current-span
   #:with-span
   #:with-otel-span

   ;; Trace-correlated logs, labeled OTel metrics, export snapshot, provider lifecycle, & EventRing ops (`otel.lisp`)
   #:OtelFlushSummary
   #:otel-flush-spans-ended
   #:otel-flush-logs-emitted
   #:otel-log
   #:otel-log-in-span
   #:otel-log-with-context
   #:otel-log-structured
   #:otel-filter-allows?
   #:otel-start-child-span
   #:log!
   #:metric!
   #:otel-read-recent-logs
   #:otel-recent-spans
   #:otel-configure-tracing
   #:otel-configure-tracing-full
   #:otel-configure-runtime
   #:otel-inflight-ops
   #:otel-inflight-ops-parsed
   #:otel-record-metric-labeled
   #:otel-export-snapshot
   #:otel-shutdown-providers
   #:otel-flush

   ;; Universal OTLP HTTP transport handler (works directly with `cl/effect`, zero MER dependency)
   #:OtlpSignal
   #:OtlpTraces
   #:OtlpLogs
   #:OtlpMetrics
   #:otlp-signal-code
   #:otlp-signal-from-code
   #:OtlpExportBatch
   #:otlp-batch-signal
   #:otlp-batch-method
   #:otlp-batch-url
   #:otlp-batch-headers
   #:otlp-batch-body
   #:OtlpExportResponse
   #:make-otlp-export-response
   #:otlp-response-status
   #:otlp-response-headers
   #:otlp-response-body
   #:otlp-ok-response
   #:otel-register-otlp-handler
   #:otel-register-fiber-otlp-handler))
