;;;; cl/effect_otel/package.lisp
;;;;
;;;; Public Coalton 0.2 package `#:effect-otel` unifying `crates/effect_otel`
;;;; and `crates/effect_tracing` under ONE univocal observability vocabulary.

(defpackage #:effect-otel
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:str #:coalton/string))
  (:export
   ;; Standalone OTel capability environment (`HasRuntime`, `HasOtel`, `HasTracing`, `HasMetrics`, `HasCancellation`)
   #:OtelRuntimeEnv
   #:make-otel-runtime-env

   ;; Span kinds, log levels, & span status (`otel.lisp`)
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
   #:otel-span-set-attrs
   #:otel-span-add-event
   #:otel-span-traceparent
   #:otel-span-context
   #:otel-span-end
   #:with-otel-span
   #:with-otel-span-in
   #:with-child-otel-span
   #:with-server-otel-span
   #:with-client-otel-span

   ;; Trace-correlated logs, OTel counter/histogram metrics, & async `EventRing` flush (`otel.lisp`)
   #:OtelFlushSummary
   #:otel-flush-spans-ended
   #:otel-flush-logs-emitted
   #:otel-log
   #:otel-log-in-span
   #:otel-log-with-context
   #:otel-read-recent-logs
   #:otel-configure-tracing
   #:otel-inflight-ops
   #:otel-record-counter
   #:otel-record-latency-ms
   #:otel-flush))
